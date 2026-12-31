import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/core/release_update.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/chat/chat_drawer.dart';
import 'package:mewhub/ui/chat/sidebar_widgets.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/work/work.dart';
import 'package:provider/provider.dart';

class _SidebarTestDatabase implements AppDatabase {
  _SidebarTestDatabase({this.usageRows = const []});

  final List<Map<String, Object?>> usageRows;

  @override
  Future<List<Map<String, Object?>>> usageByDay({int? days = 30}) async => usageRows;

  @override
  Future<List<WorkNode>> listWorkNodes() async => const [];

  @override
  Future<List<WorkSession>> listWorkSessions({String? nodeId, int limit = 500}) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final Future<ReleaseUpdate?> _noUpdate = Future<ReleaseUpdate?>.value(null);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    I18n.apply(AppLang.zh);
  });

  group('SidebarModeToggle labels, bespoke icons, and switching', () {
    testWidgets('renders 本地 / 云端 in zh with bespoke CustomPainter icons and switches smoothly', (tester) async {
      I18n.apply(AppLang.zh);
      var mode = AppWorkspaceMode.chat;

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: SizedBox(
              width: 316,
              child: StatefulBuilder(
                builder: (context, setState) =>
                    SidebarModeToggle(mode: mode, onChanged: (next) => setState(() => mode = next)),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // New zh labels replace old 聊天 / 工作.
      expect(find.text('本地'), findsOneWidget);
      expect(find.text('云端'), findsOneWidget);
      expect(find.text('聊天'), findsNothing);
      expect(find.text('工作'), findsNothing);

      // Bespoke vector icons replace Material chat bubble / bolt icons.
      final localIconFinder = find.byKey(const ValueKey('sidebar-mode-icon-local'));
      final cloudIconFinder = find.byKey(const ValueKey('sidebar-mode-icon-cloud'));
      expect(localIconFinder, findsOneWidget);
      expect(cloudIconFinder, findsOneWidget);
      expect(find.byIcon(Icons.chat_bubble_outline_rounded), findsNothing);
      expect(find.byIcon(Icons.bolt_rounded), findsNothing);

      final localPaint = find.descendant(of: localIconFinder, matching: find.byType(CustomPaint));
      final cloudPaint = find.descendant(of: cloudIconFinder, matching: find.byType(CustomPaint));
      expect(localPaint, findsOneWidget);
      expect(cloudPaint, findsOneWidget);
      expect(tester.widget<CustomPaint>(localPaint).painter, isNotNull);
      expect(tester.widget<CustomPaint>(cloudPaint).painter, isNotNull);

      // Initial active state: Local selected, pill aligned to start.
      expect(tester.widget<SidebarModeIcon>(localIconFinder).selected, isTrue);
      expect(tester.widget<SidebarModeIcon>(cloudIconFinder).selected, isFalse);
      expect(tester.widget<AnimatedAlign>(find.byType(AnimatedAlign)).alignment, AlignmentDirectional.centerStart);

      // Tap Cloud segment and verify smooth state + pill transition.
      await tester.tap(find.byKey(const ValueKey('sidebar-mode-work')));
      await tester.pumpAndSettle();
      expect(mode, AppWorkspaceMode.work);
      expect(tester.widget<SidebarModeIcon>(localIconFinder).selected, isFalse);
      expect(tester.widget<SidebarModeIcon>(cloudIconFinder).selected, isTrue);
      expect(tester.widget<AnimatedAlign>(find.byType(AnimatedAlign)).alignment, AlignmentDirectional.centerEnd);

      // Tap Local segment to switch back.
      await tester.tap(find.byKey(const ValueKey('sidebar-mode-chat')));
      await tester.pumpAndSettle();
      expect(mode, AppWorkspaceMode.chat);
      expect(tester.widget<SidebarModeIcon>(localIconFinder).selected, isTrue);
      expect(tester.widget<SidebarModeIcon>(cloudIconFinder).selected, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders Local / Cloud in en across light and dark themes with badges and zero overflow', (
      tester,
    ) async {
      I18n.apply(AppLang.en);

      for (final theme in [MewTheme.light(0), MewTheme.dark(0)]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.2)),
              child: Scaffold(
                body: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 240,
                      child: SidebarModeToggle(mode: AppWorkspaceMode.chat, pendingApprovals: 12, onChanged: (_) {}),
                    ),
                    SizedBox(
                      width: 240,
                      child: SidebarModeToggle(mode: AppWorkspaceMode.work, unreadCompletedCount: 3, onChanged: (_) {}),
                    ),
                    SizedBox(
                      width: 240,
                      child: SidebarModeToggle(mode: AppWorkspaceMode.work, runningCount: 2, onChanged: (_) {}),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Local'), findsNWidgets(3));
        expect(find.text('Cloud'), findsNWidgets(3));
        expect(find.text('Chat'), findsNothing);
        expect(find.text('Work'), findsNothing);
        expect(find.text('9+'), findsOneWidget);
        expect(find.byKey(const ValueKey('sidebar-mode-work-unread')), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('optical centers of custom icons align with text labels on both segments', (tester) async {
      I18n.apply(AppLang.zh);

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: SizedBox(
              width: 316,
              child: SidebarModeToggle(mode: AppWorkspaceMode.chat, onChanged: (_) {}),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final localIconCenter = tester.getCenter(find.byKey(const ValueKey('sidebar-mode-icon-local')));
      final localTextCenter = tester.getCenter(find.text('本地'));
      final cloudIconCenter = tester.getCenter(find.byKey(const ValueKey('sidebar-mode-icon-cloud')));
      final cloudTextCenter = tester.getCenter(find.text('云端'));

      expect((localIconCenter.dy - localTextCenter.dy).abs(), lessThanOrEqualTo(1.5));
      expect((cloudIconCenter.dy - cloudTextCenter.dy).abs(), lessThanOrEqualTo(1.5));
      expect((localIconCenter.dy - cloudIconCenter.dy).abs(), lessThanOrEqualTo(0.5));
      expect(tester.takeException(), isNull);
    });
  });

  group('Full ChatDrawer sidebar alignment, labels, and compact-width safety', () {
    late Directory sandbox;
    late SettingsStore store;
    late AppState app;
    late WorkAppState work;

    setUp(() async {
      I18n.apply(AppLang.zh);
      sandbox = await Directory.systemTemp.createTemp('mewhub_sidebar_switcher_');
      AppPaths.support = sandbox;
      AppPaths.cache = sandbox;
      FlutterSecureStorage.setMockInitialValues({});
      store = await SettingsStore.load();
      I18n.apply(AppLang.zh);
      final db = _SidebarTestDatabase(
        usageRows: const [
          {'input': 22000000, 'output': 111700, 'cached': 21200000},
        ],
      );
      app = AppState(store: store, db: db);
      app.conversations = [
        ConversationSummary(
          id: 'conv-pinned',
          assistantId: store.value.currentAssistantId,
          title: '兑换码购买与违规处理公告',
          pinned: true,
          updatedAt: DateTime.now(),
          createdAt: DateTime.now(),
          preview: '公告详情',
        ),
        ConversationSummary(
          id: 'conv-recent',
          assistantId: store.value.currentAssistantId,
          title: 'hi (分支)',
          pinned: false,
          updatedAt: DateTime.now().subtract(const Duration(days: 1)),
          createdAt: DateTime.now().subtract(const Duration(days: 1)),
          preview: 'hi',
        ),
      ];
      work = WorkAppState(store: store, db: db);
      await work.init(autoConnect: false);
    });

    tearDown(() async {
      work.dispose();
      app.dispose();
      await store.flush();
      store.dispose();
      for (var attempt = 0; attempt < 10; attempt++) {
        try {
          await sandbox.delete(recursive: true);
          break;
        } on FileSystemException {
          if (attempt == 9) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    });

    testWidgets('preserves inner chat labels while renaming top mode toggle and aligning all cards to 12px rail', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsStore>.value(value: store),
            ChangeNotifierProvider<AppState>.value(value: app),
            ChangeNotifierProvider<WorkAppState>.value(value: work),
          ],
          child: MaterialApp(
            theme: MewTheme.light(0),
            home: Scaffold(
              body: SizedBox(width: 316, child: ChatDrawer(embedded: true, releaseUpdate: _noUpdate)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Top mode toggle shows 本地 / 云端; inner chat actions still show 新建聊天 and folder chip 聊天.
      final toggleFinder = find.byType(SidebarModeToggle);
      expect(find.descendant(of: toggleFinder, matching: find.text('本地')), findsOneWidget);
      expect(find.descendant(of: toggleFinder, matching: find.text('云端')), findsOneWidget);
      expect(find.descendant(of: toggleFinder, matching: find.text('聊天')), findsNothing);
      expect(find.descendant(of: toggleFinder, matching: find.text('工作')), findsNothing);

      expect(find.text('新建聊天'), findsOneWidget);
      expect(
        find.descendant(of: find.byKey(const ValueKey('sidebar-chat-tab')), matching: find.text('聊天')),
        findsOneWidget,
      );

      // Verify consistent 12px horizontal alignment across cards, switcher, CTA, conversation row, and assistant card.
      final profileRect = tester.getRect(find.byKey(const ValueKey('user-profile-header')));
      final tokenRect = tester.getRect(find.byKey(const ValueKey('sidebar-today-token')));
      final newChatRect = tester.getRect(find.byKey(const ValueKey('chat-drawer-new-chat')));
      final convRect = tester.getRect(find.byKey(const ValueKey('conv-conv-pinned')));
      final assistantRect = tester.getRect(find.byKey(const ValueKey('sidebar-current-assistant')));

      expect((profileRect.left - tokenRect.left).abs(), lessThanOrEqualTo(1.5));
      expect((profileRect.right - tokenRect.right).abs(), lessThanOrEqualTo(1.5));
      expect((profileRect.left - newChatRect.left).abs(), lessThanOrEqualTo(1.5));
      expect((profileRect.right - newChatRect.right).abs(), lessThanOrEqualTo(1.5));
      expect((profileRect.left - convRect.left).abs(), lessThanOrEqualTo(1.5));
      expect((profileRect.right - convRect.right).abs(), lessThanOrEqualTo(1.5));
      expect((profileRect.left - assistantRect.left).abs(), lessThanOrEqualTo(1.5));
      expect((profileRect.right - assistantRect.right).abs(), lessThanOrEqualTo(1.5));

      expect(tester.takeException(), isNull);
    });

    testWidgets('renders full ChatDrawer cleanly in en and on compact 260px width without overflow', (tester) async {
      I18n.apply(AppLang.en);
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsStore>.value(value: store),
            ChangeNotifierProvider<AppState>.value(value: app),
            ChangeNotifierProvider<WorkAppState>.value(value: work),
          ],
          child: MaterialApp(
            theme: MewTheme.dark(0),
            home: Scaffold(
              body: SizedBox(width: 260, child: ChatDrawer(embedded: true, releaseUpdate: _noUpdate)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final toggleFinder = find.byType(SidebarModeToggle);
      expect(find.descendant(of: toggleFinder, matching: find.text('Local')), findsOneWidget);
      expect(find.descendant(of: toggleFinder, matching: find.text('Cloud')), findsOneWidget);
      expect(find.text('New chat'), findsOneWidget);

      // Switch into Cloud mode and back inside compact drawer without overflow.
      await tester.tap(find.byKey(const ValueKey('sidebar-mode-work')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sidebar-mode-chat')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('sidebar-nav-settings')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
