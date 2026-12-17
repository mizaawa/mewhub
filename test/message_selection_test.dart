import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/data/assistant.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/ui/chat/message_bubble.dart';
import 'package:mewhub/ui/theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  String? copied;
  setUp(() {
    I18n.apply(AppLang.zh);
    copied = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      },
    );
  });

  Future<void> open(WidgetTester tester, ChatMessage message) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Center(
            child: MessageBubble(
              node: MessageNode(messages: [message]),
              index: 0,
              assistant: Assistant(
                name: 'Mew',
                regexes: [AssistantRegex(find: 'hidden', replace: 'shown', visualOnly: true)],
              ),
              display: const DisplaySettings(codeLineNumbers: true),
              streaming: false,
              isLast: true,
              favorite: false,
              onAction: (_) {},
              onApprove: (_, _) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> select(WidgetTester tester, String text) async {
    final target = find.text(text, findRichText: true).first;
    await tester.longPressAt(tester.getTopLeft(target) + const Offset(9, 10));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('复制全部'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(tester.getCenter(find.text('复制全部')).dx, greaterThan(tester.getCenter(find.text('复制')).dx));
  }

  const source = '# Heading\n\n**hidden** [link](https://example.org)\n\n```dart\na * b\n```';
  testWidgets('long press copies just the rendered word, not its Markdown', (tester) async {
    await open(tester, ChatMessage.text(Role.assistant, source));
    await select(tester, 'shown link');
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(copied, 'shown');
  });
  testWidgets('select all spans paragraphs and code but not headers, reasoning or controls', (tester) async {
    await open(
      tester,
      ChatMessage(role: Role.assistant, parts: const [TextPart(source), ReasoningPart('private'), TextPart('**end**')]),
    );
    await select(tester, 'Heading');
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(copied, 'Heading\nshown link\na * b\nend');
  });
  testWidgets('copy all from code keeps source, links, fences and all text parts', (tester) async {
    await open(
      tester,
      ChatMessage(role: Role.assistant, parts: const [TextPart(source), ReasoningPart('private'), TextPart('**end**')]),
    );
    await select(tester, 'a * b');
    await tester.tap(find.text('复制全部'));
    await tester.pump();
    expect(copied, '$source\n**end**');
  });
  testWidgets('formulas stay in the rendered selection as readable symbols', (tester) async {
    await open(tester, ChatMessage.text(Role.assistant, r'Area $x^2+\pi$'));
    await select(tester, 'Area ');
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(copied, 'Area x²+π');
  });
  testWidgets('user bubbles share the same menu and keep their original source', (tester) async {
    await open(tester, ChatMessage.text(Role.user, 'hello **there**'));
    await select(tester, 'hello **there**');
    await tester.tap(find.text('复制全部'));
    await tester.pump();
    expect(copied, 'hello **there**');
  });
}
