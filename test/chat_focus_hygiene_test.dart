import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/app.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/chat/chat_page.dart';
import 'package:mewhub/ui/chat/composer.dart';
import 'package:mewhub/ui/pages/history_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

bool _anyEditableFocused(WidgetTester tester) {
  for (final element in find.byType(EditableText).evaluate()) {
    final widget = element.widget as EditableText;
    if (widget.focusNode.hasFocus) return true;
  }
  return false;
}

Future<void> _frames(WidgetTester tester, [int count = 20]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

/// Synchronizes on sqflite's FIFO lock inside `runAsync` so any in-flight DB
/// query (e.g. `SidebarTodayUsage.usageByDay`, `ExtensionsQuickSheet._loadMemories`,
/// `ChatController.editInPlace`) completes and cancels its 10s lock-watchdog timer.
Future<void> _drainDb(WidgetTester tester, AppDatabase db) async {
  await tester.pump();
  await tester.runAsync(() async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await db.conversationCount();
  });
  await tester.pump();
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
    root = await Directory.systemTemp.createTemp('mewhub_focus_hygiene_');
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
  });

  tearDown(() async {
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

  Widget buildApp() => MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: MewTheme.light(0),
      navigatorObservers: [MewUnfocusNavigatorObserver()],
      routes: {'/history': (_) => const HistoryPage()},
      home: const ChatPage(),
    ),
  );

  testWidgets('cold start, new chat, switching chats, drawer, map, sheets, routes, and resume never auto-focus IME', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final conv1 = Conversation(
      id: 'focus-c1',
      assistantId: store.value.currentAssistantId,
      title: 'First Thread',
      nodes: [
        MessageNode(id: 'n1', messages: [ChatMessage.text(Role.user, 'Hello one')]),
        MessageNode(id: 'n2', messages: [ChatMessage.text(Role.assistant, 'Reply one')]),
      ],
    );
    final conv2 = Conversation(
      id: 'focus-c2',
      assistantId: store.value.currentAssistantId,
      title: 'Second Thread',
      nodes: [
        MessageNode(id: 'n3', messages: [ChatMessage.text(Role.user, 'Hello two')]),
      ],
    );
    await tester.runAsync(() async {
      await db.saveConversation(conv1);
      await db.saveConversation(conv2);
      await app.refreshList();
      await app.openConversation(conv1.id);
    });

    await tester.pumpWidget(buildApp());
    await _frames(tester);

    // 1. Cold start: zero focus.
    expect(_anyEditableFocused(tester), isFalse);

    // 2. Open and close conversation drawer + switch conversation: zero focus.
    await tester.tap(find.byKey(const ValueKey('chat-header-drawer')));
    await _frames(tester, 25);
    await _drainDb(tester, db);
    expect(_anyEditableFocused(tester), isFalse);
    await tester.tap(find.byKey(const ValueKey('conv-focus-c2')));
    await _drainDb(tester, db);
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);

    // 3. Open and close ConversationMap (via Search messages menu): zero focus.
    await tester.tap(find.byKey(const ValueKey('chat-header-more')));
    await _frames(tester, 20);
    await tester.tap(find.text('搜索消息'));
    await _frames(tester, 25);
    expect(find.byKey(const ValueKey('map-search')), findsOneWidget);
    expect(_anyEditableFocused(tester), isFalse);
    await tester.tap(find.byKey(const ValueKey('chat-header-back')));
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);

    // 4. Open and dismiss ModelPicker: zero focus.
    await tester.tap(find.byKey(const ValueKey('chat-header-model')));
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);
    await tester.tapAt(const Offset(20, 40));
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);

    // 5. Open and dismiss Quick Sheets (MCP & Extensions & Response Style): zero focus.
    await tester.tap(find.byIcon(Icons.add_rounded));
    await _frames(tester, 20);
    expect(_anyEditableFocused(tester), isFalse);
    await tester.tap(find.byKey(const ValueKey('composer-extensions-entry')));
    await _frames(tester, 25);
    await _drainDb(tester, db);
    expect(_anyEditableFocused(tester), isFalse);
    await tester.tapAt(const Offset(20, 40));
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);

    // 6. Open and close FullScreenEditor & Edit Message sheet: zero focus.
    await tester.tap(find.byTooltip('全屏编辑'));
    await _frames(tester, 25);
    expect(find.byType(FullScreenEditor), findsOneWidget);
    expect(_anyEditableFocused(tester), isFalse);
    await tester.tap(find.byTooltip('收起'));
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);

    await tester.tap(find.byIcon(Icons.edit_outlined).first);
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);
    await tester.tap(find.text('仅保存'));
    await _drainDb(tester, db);
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);

    // 7. Tap Quick Prompt template chip: prefills composer WITHOUT focusing IME.
    await tester.tap(find.byKey(const ValueKey('composer-prompts-btn')));
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);
    await tester.tap(find.byKey(const ValueKey('prompt-card-builtin-polish')));
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);

    // 8. Tap New Chat button: zero focus.
    await tester.tap(find.byKey(const ValueKey('chat-header-new')));
    await _frames(tester, 20);
    expect(_anyEditableFocused(tester), isFalse);

    // 9. Explicitly tapping Composer TextField DOES focus it.
    final composerField = find.descendant(of: find.byType(Composer), matching: find.byType(TextField));
    await tester.tap(composerField);
    await _frames(tester, 10);
    expect(_anyEditableFocused(tester), isTrue);

    // 10. Navigating to a pushed route and popping back dismisses focus cleanly.
    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    nav.pushNamed('/history');
    await _frames(tester, 25);
    await _drainDb(tester, db);
    expect(_anyEditableFocused(tester), isFalse);
    nav.pop();
    await _frames(tester, 25);
    expect(_anyEditableFocused(tester), isFalse);

    // 11. Re-focus explicitly, then cycle app lifecycle pause -> resume: focus is dismissed on resume.
    await tester.tap(composerField);
    await _frames(tester, 10);
    expect(_anyEditableFocused(tester), isTrue);

    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
      await _frames(tester, 4);
    }
    await _drainDb(tester, db);
    expect(_anyEditableFocused(tester), isFalse);
    expect(tester.takeException(), isNull);
  });
}
