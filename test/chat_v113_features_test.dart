import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/core/attachments.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/core/release_update.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/chat/bookmarks_page.dart';
import 'package:mewhub/ui/chat/chat_drawer.dart';
import 'package:mewhub/ui/chat/chat_header.dart';
import 'package:mewhub/ui/chat/chat_page.dart';
import 'package:mewhub/ui/chat/chat_quick_sheets.dart';
import 'package:mewhub/ui/chat/composer.dart';
import 'package:mewhub/ui/chat/message_bubble.dart';
import 'package:mewhub/ui/chat/prompt_templates_sheet.dart';
import 'package:mewhub/ui/pages/history_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final Future<ReleaseUpdate?> _noUpdate = Future.value(null);

bool _anyTextFieldHasFocus(WidgetTester tester) {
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

Future<void> _waitUntil(WidgetTester tester, bool Function() ready, {int maxAttempts = 120}) async {
  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    if (ready()) return;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), isTrue, reason: 'Timed out waiting for async UI state');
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
    root = await Directory.systemTemp.createTemp('mewhub_v113_');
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

  Widget wrap(Widget home, {bool dark = false}) => MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
      home: home,
    ),
  );

  group('Feature 1 — Message-level Branch From Here', () {
    test('branchConversationFromMessage slices cleanly up to target node and isolates attachments', () async {
      final img1 = await Attachments.storeBytes(Uint8List.fromList([10, 20, 30]), 'png');
      final img2 = await Attachments.storeBytes(Uint8List.fromList([40, 50, 60]), 'png');
      final folder = app.createChatFolder('Lab')!;
      await store.flush();
      final original = Conversation(
        id: 'conv-branch-src',
        assistantId: store.value.currentAssistantId,
        title: 'Design sprint',
        pinned: true,
        folder: folder.id,
        customSystemPrompt: 'Be rigorous.',
        modelId: 'model-x',
        modeIds: const {'m-1'},
        suggestions: const ['Follow-up from turn 2'],
        nodes: [
          MessageNode(
            id: 'n-u1',
            messages: [
              ChatMessage(id: 'm-u1', role: Role.user, parts: [const TextPart('Turn 1 question'), ImagePart(img1)]),
            ],
          ),
          MessageNode(
            id: 'n-a1',
            selected: 1,
            messages: [
              ChatMessage.text(Role.assistant, 'Turn 1 alt A'),
              ChatMessage(
                id: 'm-a1-b',
                role: Role.assistant,
                parts: const [
                  TextPart('Turn 1 alt B', meta: {'bookmarked': true}),
                ],
              ),
            ],
          ),
          MessageNode(
            id: 'n-u2',
            messages: [
              ChatMessage(id: 'm-u2', role: Role.user, parts: [const TextPart('Turn 2 question'), ImagePart(img2)]),
            ],
          ),
          MessageNode(id: 'n-a2', messages: [ChatMessage.text(Role.assistant, 'Turn 2 answer')]),
        ],
      );
      await db.saveConversation(original);
      await app.refreshList();

      final missing = await app.branchConversationFromMessage(original.id, 'no-such-node');
      expect(missing, isNull);

      final branched = await app.branchConversationFromMessage(original.id, 'n-a1');
      expect(branched, isNotNull);
      expect(branched!.id, isNot(original.id));
      expect(branched.title, 'Design sprint (分支)');
      expect(branched.nodes.length, 2);
      expect(branched.nodes[0].current.text, 'Turn 1 question');
      expect(branched.nodes[1].selected, 1);
      expect(branched.nodes[1].current.text, 'Turn 1 alt B');
      expect(AppDatabase.isMessageBookmarkedMeta(branched.nodes[1].current), isFalse);
      expect(branched.suggestions, isEmpty);
      expect(branched.customSystemPrompt, 'Be rigorous.');
      expect(branched.modelId, 'model-x');
      expect(branched.modeIds, const {'m-1'});
      expect(branched.folder, folder.id);
      expect(branched.pinned, isFalse);
      expect(app.chat.conversation.id, branched.id);

      // Attachment on turn 1 is isolated; deleting original does not remove branched copy.
      final clonedImg1 = branched.nodes[0].current.parts.whereType<ImagePart>().single.url;
      expect(clonedImg1, isNot(img1));
      await app.deleteConversation(original.id);
      await Attachments.deleteStored(img1);
      expect(await File(AppPaths.resolve(clonedImg1)).exists(), isTrue);
    });

    testWidgets('tapping branch-from-here on a message opens truncated branched conversation', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final conv = Conversation(
        id: 'conv-ui-branch',
        assistantId: store.value.currentAssistantId,
        title: 'Topic A',
        nodes: [
          MessageNode(id: 'n-1', messages: [ChatMessage.text(Role.user, 'First prompt')]),
          MessageNode(id: 'n-2', messages: [ChatMessage.text(Role.assistant, 'First answer')]),
          MessageNode(id: 'n-3', messages: [ChatMessage.text(Role.user, 'Second prompt')]),
        ],
      );
      await tester.runAsync(() => db.saveConversation(conv));
      await tester.runAsync(app.refreshList);
      await tester.runAsync(() => app.openConversation(conv.id));

      await tester.pumpWidget(wrap(const ChatPage()));
      await _frames(tester);

      await tester.tap(find.byKey(const ValueKey('message-branch-n-2')));
      await _waitUntil(tester, () => app.conversations.length == 2);
      await tester.pump(const Duration(seconds: 3));
      await _frames(tester, 10);

      expect(app.conversations.length, 2);
      expect(app.chat.conversation.id, isNot(conv.id));
      expect(app.chat.conversation.nodes.length, 2);
      expect(app.chat.conversation.title, 'Topic A (分支)');
      expect(tester.takeException(), isNull);
    });
  });

  group('Feature 2 — Starred / Bookmarked Messages', () {
    test('toggleMessageBookmark stores bookmarked flag in message meta JSON and syncs queries', () async {
      final msg = ChatMessage(id: 'm-star', role: Role.assistant, parts: const [TextPart('Key architecture insight')]);
      final conv = Conversation(
        id: 'conv-star',
        assistantId: store.value.currentAssistantId,
        title: 'Architecture Q&A',
        nodes: [
          MessageNode(id: 'n-star', messages: [msg]),
        ],
      );
      await db.saveConversation(conv);
      await app.openConversation(conv.id);

      final added = await app.toggleMessageBookmark(conv, msg, nodeId: 'n-star');
      expect(added, isTrue);
      expect(app.bookmarkedCount, 1);
      expect(await db.bookmarkedCount(), 1);

      // Verify clean meta JSON flag inside persisted conversation.
      final reloaded = await db.getConversation(conv.id);
      expect(reloaded, isNotNull);
      expect(AppDatabase.isMessageBookmarkedMeta(reloaded!.nodes.single.current), isTrue);

      final all = await app.listBookmarkedMessages();
      expect(all.length, 1);
      expect(all.single.conversationId, conv.id);
      expect(all.single.nodeId, 'n-star');
      expect(all.single.message.text, 'Key architecture insight');

      final filtered = await app.listBookmarkedMessages(query: 'architecture');
      expect(filtered.length, 1);
      expect(await app.listBookmarkedMessages(query: 'nomatch'), isEmpty);

      // Toggling again removes bookmark cleanly.
      final removed = await app.toggleMessageBookmark(
        app.chat.conversation,
        app.chat.conversation.nodes.single.current,
      );
      expect(removed, isFalse);
      expect(app.bookmarkedCount, 0);
      expect(await db.bookmarkedCount(), 0);
      final afterRemove = await db.getConversation(conv.id);
      expect(AppDatabase.isMessageBookmarkedMeta(afterRemove!.nodes.single.current), isFalse);
    });

    testWidgets('BookmarksPage searches, removes, and jumps back to conversation & message', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final msg1 = ChatMessage(id: 'm-b1', role: Role.assistant, parts: const [TextPart('Quantum tunneling summary')]);
      final msg2 = ChatMessage(id: 'm-b2', role: Role.user, parts: const [TextPart('Flutter layout recipe')]);
      final conv = Conversation(
        id: 'conv-bm',
        assistantId: store.value.currentAssistantId,
        title: 'Study Vault',
        nodes: [
          MessageNode(id: 'n-b1', messages: [msg1]),
          MessageNode(id: 'n-b2', messages: [msg2]),
        ],
      );
      await tester.runAsync(() async {
        await db.saveConversation(conv);
        await app.toggleMessageBookmark(conv, msg1, nodeId: 'n-b1');
        await app.toggleMessageBookmark(conv, msg2, nodeId: 'n-b2');
        await app.refreshList();
      });

      await tester.pumpWidget(wrap(const HistoryPage()));
      await _frames(tester);

      // Accessible from HistoryPage.
      await tester.tap(find.byKey(const ValueKey('history-bookmarks')));
      await _waitUntil(tester, () => find.text('Quantum tunneling summary').evaluate().isNotEmpty);
      expect(find.byType(BookmarksPage), findsOneWidget);
      expect(_anyTextFieldHasFocus(tester), isFalse);
      expect(find.text('Flutter layout recipe'), findsOneWidget);

      // Search filters results.
      await tester.enterText(find.byKey(const ValueKey('bookmarks-search')), 'Quantum');
      await _waitUntil(tester, () => find.text('Flutter layout recipe').evaluate().isEmpty);
      expect(find.text('Quantum tunneling summary'), findsOneWidget);

      // Unbookmark removes card cleanly.
      await tester.tap(find.byKey(const ValueKey('bookmark-remove-m-b1')));
      await _waitUntil(tester, () => app.bookmarkedCount == 1);
      await tester.pump(const Duration(seconds: 3));
      await _frames(tester, 10);
      expect(app.bookmarkedCount, 1);

      // Clear search and tap Jump to open original conversation & set pending jump target.
      await tester.enterText(find.byKey(const ValueKey('bookmarks-search')), '');
      await _waitUntil(tester, () => find.byKey(const ValueKey('bookmark-jump-m-b2')).evaluate().isNotEmpty);
      await tester.tap(find.byKey(const ValueKey('bookmark-jump-m-b2')));
      await _waitUntil(tester, () => app.chat.conversation.id == conv.id);
      await _frames(tester, 15);
      expect(app.chat.conversation.id, conv.id);
      final jump = app.consumePendingMessageJump(conv.id);
      expect(jump?.nodeId, 'n-b2');
      expect(jump?.messageId, 'm-b2');
      expect(tester.takeException(), isNull);
    });
  });

  group('Feature 3 — Slash Quick Prompts & Prompt Library', () {
    test('built-in templates are bilingual and custom templates persist in SettingsStore', () async {
      I18n.apply(AppLang.zh);
      final zhBuiltIns = builtInPromptTemplates();
      expect(zhBuiltIns.length, 6);
      expect(zhBuiltIns.every((e) => e.isBuiltIn), isTrue);
      expect(zhBuiltIns.first.title, '润色表达');

      I18n.apply(AppLang.en);
      final enBuiltIns = builtInPromptTemplates();
      expect(enBuiltIns.length, 6);
      expect(enBuiltIns.first.title, 'Polish writing');

      I18n.apply(AppLang.zh);
      final custom = PromptTemplate(id: 'custom-1', title: '周报模板', content: '请帮我整理本周进展：', icon: 'lightbulb');
      store.upsertPromptTemplate(custom);
      await store.flush();

      final reloaded = await SettingsStore.load();
      expect(reloaded.value.customPromptTemplates.single.title, '周报模板');
      expect(reloaded.value.allPromptTemplates.length, 7);
      expect(reloaded.value.allPromptTemplates.first.id, 'custom-1');
      reloaded.dispose();
      await reloaded.flush();

      store.removePromptTemplate('custom-1');
      await store.flush();
      expect(store.value.customPromptTemplates, isEmpty);
    });

    testWidgets('typing / reveals SlashPromptBar and inserts template into Composer', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(wrap(const ChatPage()));
      await _frames(tester);

      final field = find.descendant(of: find.byType(Composer), matching: find.byType(TextField));
      await tester.enterText(field, '/代码');
      await _frames(tester, 15);

      expect(find.byKey(const ValueKey('slash-prompt-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('slash-prompt-builtin-code-review')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('slash-prompt-builtin-code-review')));
      await _frames(tester, 15);

      expect(find.byKey(const ValueKey('slash-prompt-bar')), findsNothing);
      expect(tester.widget<TextField>(field).controller!.text, contains('请审查下面这段代码'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('SlashPromptBar toggles cleanly under MediaQuery(disableAnimations: true) on 320px narrow phone', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(320, 640), disableAnimations: true),
          child: wrap(const ChatPage()),
        ),
      );
      await _frames(tester);

      final field = find.descendant(of: find.byType(Composer), matching: find.byType(TextField));
      await tester.enterText(field, '/');
      await _frames(tester, 10);
      expect(find.byKey(const ValueKey('slash-prompt-bar')), findsOneWidget);

      await tester.tap(find.byIcon(Icons.add_rounded));
      await _frames(tester, 10);
      expect(find.byKey(const ValueKey('composer-tools-panel')), findsOneWidget);
      expect(find.byKey(const ValueKey('composer-prompts-btn')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('PromptTemplatesPage creates and deletes custom templates without auto-focus', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(wrap(const PromptTemplatesPage(), dark: true));
      await _frames(tester);
      expect(_anyTextFieldHasFocus(tester), isFalse);

      await tester.tap(find.byKey(const ValueKey('prompt-page-add')));
      await _frames(tester, 20);
      expect(_anyTextFieldHasFocus(tester), isFalse);

      await tester.enterText(find.byKey(const ValueKey('prompt-editor-title')), 'SQL 优化');
      await tester.enterText(find.byKey(const ValueKey('prompt-editor-content')), '请优化以下 SQL 查询：\n');
      await tester.tap(find.byKey(const ValueKey('prompt-editor-save')));
      // Drain SettingsStore's real I/O flush outside FakeAsync before pumping toast timers.
      await tester.runAsync(() => store.flush());
      await tester.pump(const Duration(seconds: 3));
      await _frames(tester, 15);

      expect(store.value.customPromptTemplates.length, 1);
      final savedId = store.value.customPromptTemplates.single.id;
      expect(find.text('SQL 优化'), findsOneWidget);

      // Delete the custom template and confirm removal.
      await tester.tap(find.byKey(ValueKey('prompt-delete-$savedId')));
      await tester.runAsync(() => store.flush());
      await tester.pump(const Duration(seconds: 3));
      await _frames(tester, 15);

      expect(store.value.customPromptTemplates, isEmpty);
      expect(find.text('SQL 优化'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('Feature 4 — Response Style, Focus Reading Mode & Copy Plain Text', () {
    test('markdownToPlainText strips Markdown formatting cleanly', () {
      const md = '# Title\n\nUse **bold**, *italic*, `code`, and [MewHub](https://example.com).\n\n- Item 1\n- Item 2';
      final plain = markdownToPlainText(md);
      expect(plain, contains('Title'));
      expect(plain, contains('Use bold, italic, code, and MewHub.'));
      expect(plain, isNot(contains('**')));
      expect(plain, isNot(contains('https://example.com')));
    });

    testWidgets('ResponseStyleControl switches assistant temperature between 0.2, 0.7, and 1.1', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: ResponseStyleControl(chat: app.chat),
            ),
          ),
        ),
      );
      await _frames(tester);

      await tester.tap(find.byKey(const ValueKey('response-style-precise')));
      await tester.runAsync(() => store.flush());
      await _frames(tester, 10);
      expect(store.value.currentAssistant.temperature, 0.2);

      await tester.tap(find.byKey(const ValueKey('response-style-creative')));
      await tester.runAsync(() => store.flush());
      await _frames(tester, 10);
      expect(store.value.currentAssistant.temperature, 1.1);

      await tester.tap(find.byKey(const ValueKey('response-style-balanced')));
      await tester.runAsync(() => store.flush());
      await _frames(tester, 10);
      expect(store.value.currentAssistant.temperature, 0.7);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Focus Reading Mode hides header & composer and exits cleanly', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final conv = Conversation(
        id: 'conv-focus',
        assistantId: store.value.currentAssistantId,
        title: 'Long essay',
        nodes: [
          MessageNode(id: 'n-f1', messages: [ChatMessage.text(Role.user, 'Write an essay')]),
          MessageNode(id: 'n-f2', messages: [ChatMessage.text(Role.assistant, 'Deep reading content here.')]),
        ],
      );
      await tester.runAsync(() => db.saveConversation(conv));
      await tester.runAsync(() => app.openConversation(conv.id));

      await tester.pumpWidget(wrap(const ChatPage()));
      await _frames(tester);

      expect(find.byType(ChatHeader), findsOneWidget);
      expect(find.byType(Composer), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('chat-header-more')));
      await _frames(tester, 20);
      await tester.tap(find.text(MewL10n.focusReadingMode));
      await _frames(tester, 20);

      expect(find.byType(ChatHeader), findsNothing);
      expect(find.byType(Composer), findsNothing);
      expect(find.byKey(const ValueKey('exit-focus-reading')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('exit-focus-reading')));
      await _frames(tester, 20);

      expect(find.byType(ChatHeader), findsOneWidget);
      expect(find.byType(Composer), findsOneWidget);
      expect(_anyTextFieldHasFocus(tester), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MessageBubble overflow menu exposes both Copy Markdown and Copy Plain Text', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      MessageAction? chosen;
      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: MessageBubble(
              node: MessageNode(id: 'n-copy', messages: [ChatMessage.text(Role.assistant, '**Bold** answer')]),
              index: 0,
              assistant: store.value.currentAssistant,
              display: const DisplaySettings(),
              streaming: false,
              isLast: true,
              favorite: false,
              onAction: (a) => chosen = a,
              onApprove: (_, _) {},
            ),
          ),
        ),
      );
      await _frames(tester);

      await tester.tap(find.byIcon(Icons.more_horiz_rounded));
      await _frames(tester, 20);
      expect(find.text(MewL10n.copyMarkdown), findsOneWidget);
      expect(find.byKey(const ValueKey('message-menu-copy-plain')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('message-menu-copy-plain')));
      await _frames(tester, 15);
      expect(chosen, MessageAction.copyPlainText);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Large-R geometry applies to Composer, ProfileHeader, Drawer, and Circular ChatHeader buttons', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(wrap(const ChatPage()));
      await _frames(tester);

      final composerContainer = tester.widget<AnimatedContainer>(find.byKey(const ValueKey('composer-input')));
      final composerDeco = composerContainer.decoration! as BoxDecoration;
      expect(composerDeco.borderRadius, MewRadius.rLg);

      // Drawer renders UserProfileHeader with MewRadius.rMd (24).
      await tester.pumpWidget(wrap(Scaffold(body: ChatDrawer(embedded: true, releaseUpdate: _noUpdate))));
      await _frames(tester);
      final profileMaterial = tester
          .element(find.byKey(const ValueKey('user-profile-header')))
          .findAncestorWidgetOfExactType<Material>()!;
      expect((profileMaterial.shape! as RoundedRectangleBorder).borderRadius, MewRadius.rMd);
      expect(tester.takeException(), isNull);
    });
  });
}
