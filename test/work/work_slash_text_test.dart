import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ui/work/work_slash_text.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/work/work.dart';

void main() {
  test('highlights only the leading command; paths and prose stay plain', () {
    const colors = ColorScheme.light();
    for (final prompt in ['/plan 修复', '/INIT', '/review\nfocus', '/skill:check arg', '/my-tool  x']) {
      final span = workSlashSpan(prompt, colors)!;
      expect(span.toPlainText(), prompt);
      final token = span.children!.first as TextSpan;
      expect(token.text, prompt.split(RegExp(r'\s')).first);
      expect(token.style!.fontWeight, FontWeight.w800);
      expect(token.style!.color, colors.primary);
      expect(token.style!.backgroundColor, isNull);
    }
    for (final prompt in ['read /plan now', '/tmp/file.txt', 'https://example.com', '/plan.md', '/']) {
      expect(workSlashSpan(prompt, colors), isNull);
    }
  });

  test('command completion adds exactly one editable space at the caret on all three engines', () {
    TextEditingValue edit(String text) => TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    for (final engine in ['codex-appserver', 'claude-code', 'opencode']) {
      final formatter = WorkSlashSpaceFormatter(engine);
      final completed = formatter.formatEditUpdate(edit('/pla'), edit('/plan'));
      expect(completed, edit('/plan '));
      expect(formatter.formatEditUpdate(completed, edit('/plan  ')), completed);
      expect(formatter.formatEditUpdate(completed, edit('/plan')), edit('/plan'));
      expect(formatter.formatEditUpdate(edit(''), edit('/review')), edit('/review '));
      expect(formatter.formatEditUpdate(edit(''), edit('/shell')), edit('/shell '));
      for (final input in ['/pla', '/sh', '/plan test', '/plan\nabc', '/tmp/x', '/unknown', 'a /plan']) {
        expect(formatter.formatEditUpdate(edit(''), edit(input)), edit(input));
      }
      final composing = edit('/plan').copyWith(composing: const TextRange(start: 1, end: 5));
      expect(formatter.formatEditUpdate(edit('/pla'), composing), composing);
      expect(formatter.formatEditUpdate(composing, edit('/plan')), completed);
      final middle = edit('/plan').copyWith(selection: const TextSelection.collapsed(offset: 2));
      expect(formatter.formatEditUpdate(edit('/pln'), middle), middle);
    }
  });

  test('completion and Chinese composition preserve the same text-only highlight', () {
    const colors = ColorScheme.light(primary: Color(0xFFB27842), tertiary: Color(0xFF006B52));
    final partial = workSlashSpan('/pla', colors)!;
    final style = (partial.children!.first as TextSpan).style!;
    expect(style.color, colors.primary);
    expect(style.backgroundColor, isNull);
    expect(style.letterSpacing, isNull);
    for (final text in ['/plan', '/plan ', '/plan 修改']) {
      final span = workSlashSpan(text, colors)!;
      expect((span.children!.first as TextSpan).style, style);
      expect(span.toPlainText(), text);
      if (text.length > 5) {
        expect((span.children![1] as TextSpan).style, isNull);
      }
    }
    final composing = workSlashSpan('/plan 修改', colors, composing: const TextRange(start: 6, end: 8))!;
    expect((composing.children!.first as TextSpan).style, style);
    expect(composing.toPlainText(), '/plan 修改');
    expect((composing.children![2] as TextSpan).style!.decoration, TextDecoration.underline);
  });

  testWidgets('slash command stays selectable and distinct in the timeline and composer', (tester) async {
    const raw = '/plan  修改界面\n并验证 /src/ui';
    final controller = WorkPromptEditingController()..text = raw;
    addTearDown(controller.dispose);
    for (final brightness in Brightness.values) {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Scaffold(
            body: Column(
              children: [
                const WorkUserPromptBubble(
                  entry: UserPromptEntry(id: '1', seq: 1, tsMs: 1, text: raw),
                ),
                TextField(controller: controller),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final bubble = tester.widget<SelectableText>(find.byType(SelectableText));
      final span = bubble.textSpan!;
      expect(span.toPlainText(), raw);
      final token = span.children!.first as TextSpan;
      expect(token.text, '/plan');
      expect(token.style!.fontWeight, FontWeight.w800);
      expect(token.style!.backgroundColor, isNull);
      expect(token.style!.color, Theme.of(tester.element(find.byType(SelectableText))).colorScheme.primary);
      final editing = controller.buildTextSpan(context: tester.element(find.byType(TextField)), withComposing: true);
      expect(editing.toPlainText(), raw);
      expect((editing.children!.first as TextSpan).style, token.style);
    }
  });
}
