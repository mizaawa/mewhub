import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/data/assistant.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/ui/chat/chat_export_sheet.dart';
import 'package:mewhub/ui/chat/chat_header.dart';
import 'package:mewhub/ui/chat/conversation_map.dart';
import 'package:mewhub/ui/export.dart';
import 'package:mewhub/ui/theme.dart';

void main() {
  setUp(() => I18n.apply(AppLang.zh));
  final assistant = Assistant(name: '喵酱');
  MessageNode node(Role role, String text) => MessageNode(messages: [ChatMessage.text(role, text)]);
  final chat = Conversation(
    assistantId: assistant.id,
    title: 'Test chat',
    nodes: [
      node(Role.user, 'question'),
      MessageNode(
        id: 'reply',
        selected: 1,
        messages: [
          ChatMessage.text(Role.assistant, 'unused branch'),
          ChatMessage(
            role: Role.assistant,
            parts: const [
              ReasoningPart('reasoning'),
              TextPart('**answer** [link](https://example.org)'),
              ToolPart(callId: 't', name: 'lookup', input: 'private parameter'),
            ],
          ),
        ],
      ),
    ],
  );

  test('map handles greetings, checkpoints, missing replies and multiple replies', () {
    final checkpoint = MessageNode(
      messages: [
        ChatMessage(
          role: Role.user,
          parts: const [
            TextPart('summary', meta: {'summary': true}),
          ],
        ),
      ],
    );
    expect(
      conversationRounds([
        node(Role.assistant, 'Hi'),
        ...chat.nodes,
        node(Role.assistant, 'More'),
        checkpoint,
        node(Role.assistant, 'after'),
        chat.nodes.first,
      ]),
      [(0, 0), (1, 3), (4, 4), (5, 5), (6, 6)],
    );
    expect(messagePreview(chat.nodes.last.current, assistant), 'answer link lookup');
  });
  test('Markdown contains only current branches, keeps formatting and opts in to reasoning', () {
    final md = ConversationExport.markdown(chat);
    expect(md, contains('**answer** [link](https://example.org)'));
    for (final excluded in ['reasoning', 'unused branch', 'private parameter']) {
      expect(md, isNot(contains(excluded)));
    }
    expect(ConversationExport.markdown(chat, includeReasoning: true), contains('reasoning'));
  });

  testWidgets('export selection, Markdown and PNG preview match the chosen messages', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.dark(3),
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TextButton(onPressed: () => showChatExportSheet(context, chat, assistant), child: const Text('Open')),
          ),
        ),
      ),
    );
    Future<void> tap(String text) async {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    await tap('Open');
    await tap('取消全选');
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await tester.tap(find.byKey(const ValueKey('export-reply')));
    await tester.pumpAndSettle();
    await tap('下一步');
    expect(find.textContaining('**answer**'), findsOneWidget);
    expect(find.textContaining('question'), findsNothing);
    expect(find.textContaining('reasoning'), findsNothing);
    await tap('包含思考过程');
    expect(find.textContaining('reasoning'), findsOneWidget);
    await tap('图片');
    expect(find.byType(ExportTranscript), findsOneWidget);
    expect(find.text('reasoning'), findsOneWidget);
    expect(find.text('question'), findsNothing);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('分享'), findsOneWidget);
    await tap('展开思考过程');
    expect(find.text('reasoning'), findsNothing);
    expect(find.text('思考过程已折叠'), findsOneWidget);
    await tester.runAsync(() async {
      final boundary = tester
          .element(find.byType(ExportTranscript))
          .findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;
      final image = await boundary.toImage();
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      expect(png!.getUint32(0), 0x89504e47);
      image.dispose();
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow header keeps the provider, title and two actions accessible', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var selected = '';
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(4),
        home: Scaffold(
          appBar: ChatHeader(
            title: '建立法求解函数切线题',
            assistant: '小杂鱼',
            model: 'claude-opus-5-5',
            provider: '杂鱼-Claude',
            onDrawer: () {},
            onRename: () => selected = 'rename',
            onModel: () => selected = 'model',
            onNew: () {},
            onMenu: (_) {},
            inMap: false,
            hasMessages: true,
            onCloseMap: () {},
          ),
        ),
      ),
    );
    expect(find.text('小杂鱼 / claude-opus-5-5'), findsOneWidget);
    expect(find.text(' (杂鱼-Claude)'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('chat-title')));
    expect(selected, 'rename');
    await tester.tap(find.byKey(const ValueKey('chat-header-model')));
    expect(selected, 'model');
    expect(tester.takeException(), isNull);
  });
}
