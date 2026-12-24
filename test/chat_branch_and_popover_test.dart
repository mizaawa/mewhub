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
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/chat/chat_drawer.dart';
import 'package:mewhub/ui/chat/chat_header.dart';
import 'package:mewhub/ui/pages/history_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final Future<ReleaseUpdate?> _noUpdate = Future.value(null);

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
    root = await Directory.systemTemp.createTemp('mewhub_branch_popover_');
    AppPaths.support = root;
    AppPaths.cache = root;
    await AppPaths.files.create(recursive: true);
    FlutterSecureStorage.setMockInitialValues({});
    store = await SettingsStore.load();
    store.update((s) => s.copyWith(language: AppLang.zh));
    I18n.apply(AppLang.zh);
    db = await AppDatabase.open('${root.path}/mewhub.db');
    app = AppState(store: store, db: db);
  });

  tearDown(() async {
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
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('formatBranchTitle appends and increments localized suffixes without stacking', () {
    expect(AppDatabase.formatBranchTitle('量子计算', branchLabel: '分支'), '量子计算 (分支)');
    expect(AppDatabase.formatBranchTitle('量子计算 (分支)', branchLabel: '分支'), '量子计算 (分支 2)');
    expect(AppDatabase.formatBranchTitle('量子计算 (分支 2)', branchLabel: '分支'), '量子计算 (分支 3)');
    expect(AppDatabase.formatBranchTitle('Quantum (Branch)', branchLabel: 'Branch'), 'Quantum (Branch 2)');
    expect(AppDatabase.formatBranchTitle('Quantum (分支)', branchLabel: 'Branch'), 'Quantum (Branch 2)');
    expect(
      AppDatabase.formatBranchTitle('', branchLabel: 'Branch', emptyTitleFallback: 'New chat'),
      'New chat (Branch)',
    );
  });

  test('branchConversation deep-copies metadata, multi-branch nodes, and isolates local attachments', () async {
    final imgPath = await Attachments.storeBytes(Uint8List.fromList([1, 2, 3, 4, 5]), 'png');
    final docPath = await Attachments.storeBytes(Uint8List.fromList('hello spec'.codeUnits), 'txt');

    final folder = app.createChatFolder('Research')!;
    final original = Conversation(
      assistantId: store.value.currentAssistantId,
      title: 'Architecture notes',
      pinned: true,
      folder: folder.id,
      customSystemPrompt: 'Be concise and rigorous.',
      modelId: 'custom-model-1',
      modeIds: const {'mode-deep'},
      suggestions: const ['Next step?'],
      nodes: [
        MessageNode(
          id: 'n-summary',
          messages: [
            ChatMessage(
              id: 'm-summary',
              role: Role.user,
              parts: const [
                TextPart('Earlier summary', meta: {'summary': true}),
              ],
            ),
          ],
        ),
        MessageNode(
          id: 'n-user',
          messages: [
            ChatMessage(
              id: 'm-user',
              role: Role.user,
              parts: [
                const TextPart('Analyze this diagram and spec'),
                ImagePart(imgPath, meta: const {'source': 'upload'}),
                DocumentPart(path: docPath, fileName: 'spec.txt', mime: 'text/plain', extractedText: 'hello spec'),
              ],
            ),
          ],
        ),
        MessageNode(
          id: 'n-assistant',
          selected: 1,
          messages: [
            ChatMessage.text(Role.assistant, 'Draft reply v1'),
            ChatMessage(
              id: 'm-assistant-2',
              role: Role.assistant,
              modelId: 'custom-model-1',
              modelName: 'Claude Test',
              usage: const TokenUsage(input: 400, output: 120, cached: 100, reasoning: 60),
              translation: '中文译文',
              interrupted: true,
              parts: [
                ReasoningPart(
                  'Checking constraints',
                  startedAt: DateTime(2026, 11, 8, 10, 0),
                  finishedAt: DateTime(2026, 11, 8, 10, 0, 2),
                  meta: const {'signature': 'sig-xyz'},
                ),
                const ToolPart(callId: 'call-1', name: 'calculate', input: '{"expression":"2+2"}', output: '4'),
                const CitationsPart([Citation(title: 'Doc', url: 'https://example.org', snippet: 'ref')]),
                const TextPart('Final structured answer'),
              ],
            ),
          ],
        ),
      ],
    );
    await db.saveConversation(original);
    await db.setPinned(original.id, true);
    await app.refreshList();

    final branched = await app.branchConversation(original.id);
    expect(branched, isNotNull);
    expect(branched!.id, isNot(original.id));
    expect(branched.title, 'Architecture notes (分支)');
    expect(branched.pinned, isFalse);
    expect(branched.assistantId, original.assistantId);
    expect(branched.folder, folder.id);
    expect(branched.customSystemPrompt, original.customSystemPrompt);
    expect(branched.modelId, original.modelId);
    expect(branched.modeIds, original.modeIds);
    expect(branched.suggestions, original.suggestions);
    expect(app.chat.conversation.id, branched.id);
    expect(app.conversations.length, 2);

    // Every node and message has fresh IDs while preserving structure and content.
    expect(branched.nodes.length, original.nodes.length);
    for (var i = 0; i < original.nodes.length; i++) {
      expect(branched.nodes[i].id, isNot(original.nodes[i].id));
      expect(branched.nodes[i].selected, original.nodes[i].selected);
      expect(branched.nodes[i].messages.length, original.nodes[i].messages.length);
      for (var j = 0; j < original.nodes[i].messages.length; j++) {
        expect(branched.nodes[i].messages[j].id, isNot(original.nodes[i].messages[j].id));
      }
    }

    // Compression marker, reasoning, tool call, citations, translation & usage survived.
    final summaryPart = branched.nodes[0].current.parts.single as TextPart;
    expect(summaryPart.meta?['summary'], isTrue);
    final reply = branched.nodes[2].current;
    expect(reply.text, 'Final structured answer');
    expect(reply.reasoningText, 'Checking constraints');
    expect(reply.toolCalls.single.output, '4');
    expect(reply.translation, '中文译文');
    expect(reply.interrupted, isTrue);
    expect(reply.usage?.total, 520);

    // Local attachment files were cloned to independent sandbox paths.
    final clonedImg = branched.nodes[1].current.parts.whereType<ImagePart>().single.url;
    final clonedDoc = branched.nodes[1].current.parts.whereType<DocumentPart>().single.path;
    expect(clonedImg, isNot(imgPath));
    expect(clonedDoc, isNot(docPath));
    expect(await File(AppPaths.resolve(clonedImg)).readAsBytes(), [1, 2, 3, 4, 5]);
    expect(await File(AppPaths.resolve(clonedDoc)).readAsString(), 'hello spec');

    // Deleting original conversation and its stored attachments must not corrupt the branch.
    await app.deleteConversation(original.id);
    await Attachments.deleteStored(imgPath);
    await Attachments.deleteStored(docPath);
    expect(await File(AppPaths.resolve(imgPath)).exists(), isFalse);
    expect(await File(AppPaths.resolve(clonedImg)).exists(), isTrue);
    expect(await File(AppPaths.resolve(clonedDoc)).exists(), isTrue);

    // Reloading from SQLite confirms full persistence.
    final reloaded = await db.getConversation(branched.id);
    expect(reloaded, isNotNull);
    expect(reloaded!.nodes.length, 3);
    expect(reloaded.nodes[2].current.text, 'Final structured answer');
  });

  Future<void> waitUntil(WidgetTester tester, bool Function() ready) async {
    for (var attempt = 0; attempt < 200; attempt++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 16));
      if (ready()) return;
    }
    expect(ready(), isTrue, reason: 'Timed out waiting for async operation');
  }

  testWidgets('sidebar long-press opens compact anchored popover (not bottom sheet) and branches chat', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 32, bottom: 24);
    tester.view.viewPadding = const FakeViewPadding(top: 32, bottom: 24);
    addTearDown(tester.view.reset);

    for (var i = 0; i < 10; i++) {
      final chat = Conversation(
        id: 'chat-$i',
        assistantId: store.value.currentAssistantId,
        title: 'Conversation $i',
        nodes: [
          MessageNode(messages: [ChatMessage.text(Role.user, 'Prompt $i')]),
        ],
        updatedAt: DateTime(2026, 11, 8, 12, i),
      );
      await tester.runAsync(() => db.saveConversation(chat));
    }
    await tester.runAsync(app.refreshList);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsStore>.value(value: store),
          ChangeNotifierProvider<AppState>.value(value: app),
        ],
        child: MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(body: ChatDrawer(embedded: true, releaseUpdate: _noUpdate)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Scroll to the bottom of the drawer list and long-press the lowest row
    //    to verify upward flip & safe-area clamping.
    final listScrollable = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first;
    final bottomRow = find.byKey(const ValueKey('conv-chat-0'));
    await tester.scrollUntilVisible(bottomRow, 120, scrollable: listScrollable);
    await tester.pumpAndSettle();
    await tester.longPress(bottomRow);
    await tester.pumpAndSettle();

    final popover = find.byKey(const ValueKey('sidebar-conv-popover'));
    expect(popover, findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    final bottomPopoverRect = tester.getRect(popover);
    expect(bottomPopoverRect.width, lessThan(260));
    expect(bottomPopoverRect.height, lessThan(290));
    expect(bottomPopoverRect.top, greaterThanOrEqualTo(32));
    expect(bottomPopoverRect.bottom, lessThanOrEqualTo(844 - 24));
    // Dismiss by tapping outside.
    await tester.tapAt(const Offset(360, 40));
    await tester.pumpAndSettle();
    expect(popover, findsNothing);

    // 2. Scroll back to the top row and branch it via the compact popover.
    final targetRow = find.byKey(const ValueKey('conv-chat-9'));
    await tester.scrollUntilVisible(targetRow, -120, scrollable: listScrollable);
    await tester.pumpAndSettle();
    await tester.longPress(targetRow);
    await tester.pumpAndSettle();

    expect(popover, findsOneWidget);
    final rect = tester.getRect(popover);
    expect(rect.left, greaterThanOrEqualTo(10));
    expect(rect.right, lessThanOrEqualTo(380));
    expect(rect.top, greaterThanOrEqualTo(32));
    expect(rect.bottom, lessThanOrEqualTo(844 - 24));

    // Row stays highlighted while popover is open.
    final rowMaterial = tester
        .element(find.descendant(of: find.byKey(const ValueKey('dismiss-chat-9')), matching: find.byType(ListTile)))
        .findAncestorWidgetOfExactType<Material>()!;
    expect((rowMaterial.shape! as RoundedRectangleBorder).side.width, greaterThan(0));

    // Tap Branch action in the compact popover.
    await tester.tap(find.byKey(const ValueKey('conv-action-branch')));
    await waitUntil(tester, () => app.conversations.length == 11);
    // Drain the toast auto-dismiss timer cleanly.
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();

    expect(popover, findsNothing);
    expect(app.conversations.length, 11);
    expect(app.chat.conversation.title, 'Conversation 9 (分支)');
    expect(app.chat.conversation.currentMessages.single.text, 'Prompt 9');
    expect(tester.takeException(), isNull);
  });

  testWidgets('history page exposes branch button and compact long-press popover', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final chat = Conversation(
      id: 'hist-1',
      assistantId: store.value.currentAssistantId,
      title: 'History seed',
      nodes: [
        MessageNode(messages: [ChatMessage.text(Role.user, 'seed text')]),
      ],
    );
    await tester.runAsync(() => db.saveConversation(chat));
    await tester.runAsync(app.refreshList);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsStore>.value(value: store),
          ChangeNotifierProvider<AppState>.value(value: app),
        ],
        child: MaterialApp(theme: MewTheme.dark(1), home: const HistoryPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('history-branch-hist-1')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('history-branch-hist-1')));
    await waitUntil(tester, () => app.conversations.length == 2);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();

    expect(app.conversations.length, 2);
    expect(app.chat.conversation.title, 'History seed (分支)');
    expect(tester.takeException(), isNull);
  });

  for (final dark in [false, true]) {
    testWidgets('redesigned ChatHeader renders refined custom icons in light & dark mode, dark=$dark', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var drawerTapped = false;
      var newTapped = false;
      String? menuChoice;

      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? MewTheme.dark(2) : MewTheme.light(2),
          home: Scaffold(
            appBar: ChatHeader(
              title: 'Design check',
              assistant: 'MewBot',
              model: 'claude-sonnet',
              provider: 'Anthropic',
              inMap: false,
              hasMessages: true,
              onDrawer: () => drawerTapped = true,
              onRename: () {},
              onModel: () {},
              onNew: () => newTapped = true,
              onMenu: (v) => menuChoice = v,
              onCloseMap: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('chat-header-drawer')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-header-new')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-header-more')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('chat-header-drawer')));
      await tester.tap(find.byKey(const ValueKey('chat-header-new')));
      expect(drawerTapped, isTrue);
      expect(newTapped, isTrue);

      await tester.tap(find.byKey(const ValueKey('chat-header-more')));
      await tester.pumpAndSettle();
      expect(find.text(MewL10n.branchConversation), findsOneWidget);
      await tester.tap(find.text(MewL10n.branchConversation));
      await tester.pumpAndSettle();
      expect(menuChoice, 'branch');
      expect(tester.takeException(), isNull);
    });
  }
}
