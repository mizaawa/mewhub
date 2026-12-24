import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/chat/chat_controller.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/chat/chat_page.dart';
import 'package:mewhub/ui/chat/conversation_map.dart';
import 'package:mewhub/ui/chat/message_bubble.dart';
import 'package:mewhub/ui/chat/composer.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/markdown_view.dart';
import 'package:provider/provider.dart';

final _capture = Platform.environment['MEWHUB_CAPTURE_DIR'];
final _captureKey = GlobalKey();

class _Database implements AppDatabase {
  @override
  Future<List<Map<String, Object?>>> usageByDay({int? days = 30}) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #saveConversation) return Future<void>.value();
    return super.noSuchMethod(invocation);
  }
}

class _Chat extends ChatController {
  _Chat({required super.store, required super.db, required super.mcp, required super.conversation});
  bool streaming = true;
  @override
  bool get generating => streaming;
}

class _App extends AppState {
  _App({required super.store, required super.db});
  late final controller = _Chat(
    store: store,
    db: db,
    mcp: mcp,
    conversation: Conversation(
      assistantId: store.value.currentAssistantId,
      nodes: [
        for (var i = 0; i < 40; i++)
          MessageNode(
            id: 'node-$i',
            messages: [
              ChatMessage.text(i.isEven ? Role.user : Role.assistant, 'message $i\n${'content $i ' * (i % 3 + 1)}'),
            ],
          ),
      ],
    ),
  );
  @override
  _Chat get chat => controller;
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }
}

Future<void> _frames(WidgetTester tester, [int count = 40]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late SettingsStore store;
  late _App app;

  setUpAll(() async {
    if (_capture != null) {
      final bytes = await File(Platform.environment['MEWHUB_TEST_FONT']!).readAsBytes();
      for (final family in ['Roboto', 'Ahem', 'monospace']) {
        await (FontLoader(family)..addFont(Future.value(ByteData.sublistView(bytes)))).load();
      }
      await (FontLoader('MaterialIcons')..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
    }
  });

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('mewhub_reading');
    AppPaths.support = temp;
    AppPaths.cache = temp;
    FlutterSecureStorage.setMockInitialValues({});
    store = await SettingsStore.load();
    I18n.apply(AppLang.zh);
    app = _App(store: store, db: _Database());
  });

  tearDown(() async {
    app.dispose();
    store.dispose();
    // dispose queues one final save; drain it before deleting the sandbox.
    await store.flush();
    await temp.delete(recursive: true);
  });

  Future<ScrollPosition> open(WidgetTester tester, {bool dark = false, bool reduceMotion = false}) async {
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
        child: RepaintBoundary(
          key: _captureKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
              child: child!,
            ),
            home: const ChatPage(),
          ),
        ),
      ),
    );
    await _frames(tester);
    return tester.state<ScrollableState>(find.byType(Scrollable).first).position;
  }

  void grow({bool append = false}) {
    app.chat.applyExternal((c) {
      final nodes = [...c.nodes];
      if (append) {
        nodes.add(MessageNode(id: 'appended', messages: [ChatMessage.text(Role.assistant, 'new tool reply')]));
      } else {
        final last = nodes.last;
        nodes[nodes.length - 1] = last.upsert(
          last.current.copyWith(
            parts: [TextPart('${last.current.text}\n${List.generate(12, (i) => 'stream line $i').join('\n')}')],
          ),
        );
      }
      return c.copyWith(nodes: nodes);
    });
  }

  Future<void> capture(WidgetTester tester, String name) async {
    if (_capture == null) return;
    await tester.runAsync(() async {
      final boundary = _captureKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 2);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('$_capture/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  }

  for (final dark in [false, true]) {
    testWidgets('code wrapper has no background or padding, dark=$dark', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
          home: const Scaffold(body: MarkdownView(data: '```markdown\n# Title\n```')),
        ),
      );
      await _frames(tester);
      final sheet = tester.widget<MarkdownBody>(find.byType(MarkdownBody)).styleSheet!;
      final decoration = sheet.codeblockDecoration! as BoxDecoration;
      debugPrint('code wrapper: color=${decoration.color}, padding=${sheet.codeblockPadding}');
      expect(decoration.color?.a ?? 0, 0);
      expect(sheet.codeblockPadding, EdgeInsets.zero);
    });
  }

  for (final append in [false, true]) {
    testWidgets('history stays still during ${append ? 'new message' : 'stream growth'}', (tester) async {
      final position = await open(tester);
      final reversed = position.axisDirection == AxisDirection.up;
      position.jumpTo(reversed ? 180 : position.maxScrollExtent - 180);
      await _frames(tester);
      final visible = find.byType(MessageBubble).evaluate().where((e) {
        final r = tester.getRect(find.byWidget(e.widget));
        return r.top >= 130 && r.bottom < 600;
      }).toList();
      expect(visible, isNotEmpty);
      final anchor = (visible.first.widget as MessageBubble).node.id;
      final finder = find.byWidgetPredicate((w) => w is MessageBubble && w.node.id == anchor);
      final before = tester.getTopLeft(finder).dy;
      grow(append: append);
      await _frames(tester);
      expect(finder, findsOneWidget);
      final after = tester.getTopLeft(finder).dy;
      debugPrint('history anchor=$anchor before=$before after=$after drift=${after - before}');
      expect(after, closeTo(before, 0.5));
      expect(find.byKey(const ValueKey('streaming-below')), findsOneWidget);
    });
  }

  testWidgets('bottom follows growth over multiple frames', (tester) async {
    final position = await open(tester);
    final before = position.pixels;
    grow();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final first = position.pixels;
    await tester.pump(const Duration(milliseconds: 80));
    final middle = position.pixels;
    await _frames(tester, 90);
    debugPrint('follow offsets: before=$before first=$first middle=$middle final=${position.pixels}');
    expect(first, greaterThanOrEqualTo(before));
    expect(middle, greaterThan(first));
    expect(position.pixels, greaterThan(middle));
    expect(position.extentAfter, lessThan(1));
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
  });

  testWidgets('navigation appears as four compact buttons after scroll and hides at rest or bottom', (tester) async {
    final position = await open(tester);
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
    final scrollable = find.byType(Scrollable).first;
    await tester.drag(scrollable, const Offset(0, 280));
    await _frames(tester, 12);
    for (final tip in ['到最顶部', '上一条消息', '下一条消息', '到最底部']) {
      expect(find.byTooltip(tip), findsOneWidget);
    }
    expect(find.byTooltip('展开消息导航'), findsNothing);
    final tiles = find.byWidgetPredicate((w) => w.key.toString().contains('jump-tile-'));
    expect(tiles, findsNWidgets(4));
    for (final tile in tiles.evaluate()) {
      expect(tester.getSize(find.byWidget(tile.widget)), const Size(34, 34));
    }
    await _frames(tester, 180);
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
    await tester.drag(scrollable, const Offset(0, 100));
    await _frames(tester, 12);
    expect(find.byTooltip('到最顶部'), findsOneWidget);
    await tester.tap(find.byTooltip('到最顶部'));
    await _frames(tester, 60);
    expect(position.pixels, closeTo(position.minScrollExtent, 1));
    await tester.tap(find.byTooltip('下一条消息'));
    await _frames(tester, 40);
    expect(position.pixels, greaterThan(0));
    await tester.tap(find.byTooltip('上一条消息'));
    await _frames(tester, 40);
    expect(position.pixels, closeTo(position.minScrollExtent, 1));
    await tester.tap(find.byTooltip('到最底部'));
    await _frames(tester, 90);
    expect(position.extentAfter, lessThan(1));
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  Future<void> openMap(WidgetTester tester) async {
    await tester.dragFrom(const Offset(310, 320), const Offset(-240, 0));
    await _frames(tester);
    expect(find.byKey(const ValueKey('map-search')), findsOneWidget);
    expect(find.byType(Composer), findsOneWidget);
  }

  testWidgets('left swipe opens rounds, searches answers and jumps to the matching message', (tester) async {
    final position = await open(tester);
    await tester.enterText(find.byType(TextField), 'draft in progress');
    await openMap(tester);
    final search = find.byKey(const ValueKey('map-search'));
    expect(search, findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('map-count'))).data, '20');
    await capture(tester, 'map');
    await tester.enterText(search, 'no such result');
    await _frames(tester, 8);
    expect(find.text('没有找到匹配的消息'), findsOneWidget);
    await tester.enterText(search, 'MESSAGE 15');
    await _frames(tester, 8);
    expect(tester.widget<Text>(find.byKey(const ValueKey('map-count'))).data, '1');
    await tester.tap(find.byKey(const ValueKey('map-round-node-14')));
    await _frames(tester, 70);
    expect(search, findsNothing);
    expect(find.text('draft in progress'), findsOneWidget);
    expect(position.extentAfter, greaterThan(300));
    final item = find.byWidgetPredicate((w) => w is MessageBubble && w.node.id == 'node-15');
    expect(tester.getTopLeft(item).dy, closeTo(80, 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('new chat menu opens below the toolbar and dismisses on an outside tap', (tester) async {
    app.chat.streaming = false;
    app.chat.applyExternal((chat) => chat.copyWith(nodes: []));
    await open(tester);
    final more = find.byKey(const ValueKey('chat-header-more'));
    await tester.tap(more);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    final menu = find.byKey(const ValueKey('chat-menu'));
    final rect = tester.getRect(menu);
    expect(rect.right, closeTo(378, .1));
    expect(rect.top, greaterThan(tester.getBottomRight(more).dy));
    expect(find.text('本对话系统提示词'), findsOneWidget);
    expect(find.text('用量统计'), findsOneWidget);
    expect(find.text('删除对话'), findsNothing);
    await capture(tester, 'menu');
    await tester.tapAt(const Offset(20, 210));
    await _frames(tester, 14);
    expect(menu, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('header opens message search and model picker, back preserves reading position', (tester) async {
    final position = await open(tester, dark: true, reduceMotion: true);
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 220));
    await _frames(tester, 20);
    final before = position.pixels;
    await tester.tap(find.byKey(const ValueKey('chat-header-more')));
    await _frames(tester);
    expect(find.text('对话地图'), findsOneWidget);
    expect(find.text('导出对话'), findsOneWidget);
    await capture(tester, 'menu-dark');
    await tester.tap(find.text('搜索消息'));
    await _frames(tester);
    final field = find.byKey(const ValueKey('map-search'));
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isFalse);
    await capture(tester, 'map-dark');
    await tester.binding.handlePopRoute();
    await _frames(tester);
    expect(field, findsNothing);
    expect(position.pixels, closeTo(before, 1));
    await tester.tap(find.byKey(const ValueKey('chat-header-model')));
    await _frames(tester);
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('map closes by reverse swipe without losing the conversation', (tester) async {
    await open(tester);
    await openMap(tester);
    await tester.dragFrom(const Offset(80, 320), const Offset(240, 0));
    await _frames(tester);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);
    expect(find.byType(MessageBubble), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('chat tracks a deliberate left drag with the map on its right and fixed header and dock', (tester) async {
    await open(tester);
    final title = find.byKey(const ValueKey('chat-title'));
    final composer = find.byType(Composer);
    final originalTitle = tester.getTopLeft(title);
    final originalComposer = tester.getTopLeft(composer);
    await tester.dragFrom(const Offset(90, 320), const Offset(240, 0));
    await _frames(tester, 20);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);
    final drag = await tester.startGesture(const Offset(310, 320));
    await drag.moveBy(const Offset(-85, 0));
    await _frames(tester, 4);
    final messages = find.byKey(const ValueKey('chat-top-fade'));
    final map = find.byType(ConversationMap);
    // Tracking starts smoothly once the deliberate 32px horizontal slop is cleared.
    expect(tester.getTopLeft(messages).dx, closeTo(-53, .1));
    expect(tester.getTopLeft(map).dx, closeTo(tester.getTopRight(messages).dx, .1));
    expect(tester.getTopLeft(title), originalTitle);
    expect(tester.getTopLeft(composer), originalComposer);
    await drag.moveBy(const Offset(-70, 0));
    await _frames(tester, 2);
    expect(tester.getTopLeft(messages).dx, closeTo(-123, .1));
    expect(tester.getTopLeft(map).dx, closeTo(390 - 123, .1));
    await capture(tester, 'swipe');
    await drag.moveBy(const Offset(70, 0));
    await _frames(tester, 2);
    await drag.up();
    await _frames(tester, 20);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);
    expect(tester.getTopLeft(composer), originalComposer);
    expect(tester.takeException(), isNull);
  });

  testWidgets('vertical, diagonal, curved, and small horizontal scrolls never trigger the side map swipe', (
    tester,
  ) async {
    final position = await open(tester);
    final messages = find.byKey(const ValueKey('chat-top-fade'));

    // 1. Slightly diagonal thumb scrolls up and down scroll messages without budging the map.
    for (final delta in [
      const Offset(-36, 180),
      const Offset(-48, -140),
      const Offset(-58, 95),
      const Offset(-42, -70),
    ]) {
      final before = position.pixels;
      await tester.dragFrom(const Offset(260, 420), delta);
      await _frames(tester, 18);
      expect(find.byKey(const ValueKey('map-search')), findsNothing);
      expect(tester.getTopLeft(messages).dx, closeTo(0, .1));
      expect(position.pixels, isNot(closeTo(before, 1)));
    }

    // 2. Starting vertically and curving sharply left locks out the map swipe for that pointer.
    final curved = await tester.startGesture(const Offset(300, 420));
    await curved.moveBy(const Offset(0, 18));
    await tester.pump();
    await curved.moveBy(const Offset(-220, 0));
    await _frames(tester, 4);
    expect(tester.getTopLeft(messages).dx, closeTo(0, .1));
    await curved.up();
    await _frames(tester, 20);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);

    // 3. Small horizontal jitter below deliberate slop does not engage the swipe.
    final jitter = await tester.startGesture(const Offset(300, 420));
    await jitter.moveBy(const Offset(-26, 0));
    await _frames(tester, 2);
    expect(tester.getTopLeft(messages).dx, closeTo(0, .1));
    await jitter.up();
    await _frames(tester, 10);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);

    // 4. Diagonal flick and short sub-threshold horizontal pull snap back cleanly.
    await tester.flingFrom(const Offset(300, 420), const Offset(-110, 95), 950);
    await _frames(tester, 20);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);

    await tester.dragFrom(const Offset(310, 320), const Offset(-140, 0));
    await _frames(tester, 20);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);

    // 5. Scrolling near the left edge (x=22, outside tightened 18px drawer edge) does not open the drawer.
    await tester.dragFrom(const Offset(22, 420), const Offset(28, 160));
    await _frames(tester, 20);
    expect(tester.state<ScaffoldState>(find.byType(Scaffold).first).isDrawerOpen, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('map ends above the measured dock, including suggestions, draft and safe area', (tester) async {
    tester.view.padding = const FakeViewPadding(top: 36, bottom: 24);
    tester.view.viewPadding = const FakeViewPadding(top: 36, bottom: 24);
    app.chat.streaming = false;
    app.chat.applyExternal((chat) => chat.copyWith(suggestions: ['next suggestion']));
    await open(tester);
    await tester.enterText(find.byType(TextField), 'this is a draft');
    await openMap(tester);
    expect(find.text('next suggestion'), findsOneWidget);
    expect(find.text('this is a draft'), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(2));
    final list = find.byKey(const ValueKey('map-list'));
    final rect = tester.getRect(list);
    expect(rect.bottom, closeTo(tester.getTopLeft(find.byKey(const ValueKey('chat-suggestions'))).dy, .1));
    expect(tester.getRect(find.byKey(const ValueKey('map-round-node-38'))).bottom, closeTo(rect.bottom - 10, .1));
    await tester.drag(list, const Offset(0, 3000));
    await _frames(tester);
    final first = find.byKey(const ValueKey('map-round-node-0'));
    expect(tester.getTopLeft(first).dy, closeTo(rect.top, .1));
    await capture(tester, 'map-top');
    await tester.tap(find.byKey(const ValueKey('chat-header-back')));
    await _frames(tester);
    expect(find.text('this is a draft'), findsOneWidget);
    expect(find.text('next suggestion'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('every visit opens on the current reading round, not the last map scroll', (tester) async {
    final position = await open(tester);
    final list = find.byKey(const ValueKey('map-list'));
    for (final fraction in [.22, .51]) {
      position.jumpTo(position.maxScrollExtent * fraction);
      await _frames(tester);
      final item =
          find.byType(MessageBubble).evaluate().singleWhere((e) {
                final rect = tester.getRect(find.byWidget(e.widget));
                return rect.top <= 82 && rect.bottom > 82;
              }).widget
              as MessageBubble;
      final round = item.index - item.index % 2;
      final card = find.byKey(ValueKey('map-round-node-$round'));
      final before = position.pixels;
      await openMap(tester);
      final top = tester.getTopLeft(list).dy;
      expect(tester.getTopLeft(card).dy, closeTo(top, .1));
      await tester.drag(list, const Offset(0, -250));
      await _frames(tester, 30);
      await tester.binding.handlePopRoute();
      await _frames(tester);
      expect(position.pixels, closeTo(before, .1));
      await tester.tap(find.byKey(const ValueKey('chat-header-more')));
      await _frames(tester);
      await tester.tap(find.text('对话地图'));
      await _frames(tester);
      expect(tester.getTopLeft(card).dy, closeTo(top, .1));
      await tester.binding.handlePopRoute();
      await _frames(tester);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('swiping on rendered text opens the map, long press still selects', (tester) async {
    app.chat.streaming = false;
    app.chat.applyExternal(
      (c) => c.copyWith(
        nodes: [
          MessageNode(messages: [ChatMessage.text(Role.assistant, 'Long press to select this answer')]),
        ],
      ),
    );
    await open(tester);
    final answer = find.text('Long press to select this answer', findRichText: true).first;
    final start = tester.getTopLeft(answer) + const Offset(12, 10);
    await tester.longPressAt(start);
    await _frames(tester, 20);
    expect(find.text('复制全部'), findsOneWidget);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);
    await tester.tapAt(const Offset(180, 500));
    await _frames(tester, 20);
    await tester.flingFrom(tester.getCenter(answer), const Offset(-100, 0), 1100);
    await _frames(tester, 20);
    expect(find.byKey(const ValueKey('map-search')), findsOneWidget);
    expect(find.byType(Composer), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('horizontal code scrolling and the left drawer edge keep their gestures', (tester) async {
    app.chat.streaming = false;
    app.chat.applyExternal(
      (c) => c.copyWith(
        nodes: [
          MessageNode(messages: [ChatMessage.text(Role.assistant, '```dart\n${'long_code_line ' * 20}\n```')]),
        ],
      ),
    );
    await open(tester);
    final code = find.byWidgetPredicate((w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal);
    final scroll = find.descendant(of: code.first, matching: find.byType(Scrollable));
    final position = tester.state<ScrollableState>(scroll.first).position;
    await tester.drag(code.first, const Offset(-220, 0));
    await _frames(tester, 20);
    expect(position.pixels, greaterThan(0));
    expect(find.byKey(const ValueKey('map-search')), findsNothing);
    await tester.dragFrom(const Offset(4, 360), const Offset(310, 0));
    await _frames(tester);
    expect(tester.state<ScaffoldState>(find.byType(Scaffold).first).isDrawerOpen, isTrue);
    expect(find.byKey(const ValueKey('map-search')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('messages fade under the transparent header', (tester) async {
    await open(tester);
    expect(tester.widget<Scaffold>(find.byType(Scaffold).first).extendBodyBehindAppBar, isTrue);
    final mask = tester.widget<ShaderMask>(find.byKey(const ValueKey('chat-top-fade')));
    expect(mask.blendMode, BlendMode.dstIn);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Rikka scroll trigger expires independently from streaming and hides during drag', (tester) async {
    final position = await open(tester);
    final gesture = await tester.startGesture(const Offset(150, 350));
    await gesture.moveBy(const Offset(0, 250));
    await _frames(tester, 10);
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
    expect(find.byKey(const ValueKey('streaming-below')), findsOneWidget);
    await gesture.up();
    await _frames(tester, 10);
    expect(find.byKey(const ValueKey('chat-navigation')), findsOneWidget);
    final reading = position.pixels;
    for (var chunk = 0; chunk < 8; chunk++) {
      grow();
      await _frames(tester, 16);
    }
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
    expect(find.byKey(const ValueKey('streaming-below')), findsOneWidget);
    expect(position.pixels, closeTo(reading, 0.5));
    // Rikka expires a long uninterrupted scroll as well.
    final longDrag = await tester.startGesture(const Offset(150, 350));
    await longDrag.moveBy(const Offset(0, 100));
    await _frames(tester, 110);
    await longDrag.up();
    await _frames(tester, 10);
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
    // A fresh short gesture arms the controls again.
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -60));
    await _frames(tester, 10);
    expect(find.byKey(const ValueKey('chat-navigation')), findsOneWidget);
  });

  testWidgets('drag interrupts follow immediately and reaching bottom resumes it', (tester) async {
    final position = await open(tester);
    grow();
    await _frames(tester, 4);
    final gesture = await tester.startGesture(const Offset(140, 300));
    await gesture.moveBy(const Offset(0, 130));
    await _frames(tester, 3);
    final reading = position.pixels;
    for (var chunk = 0; chunk < 5; chunk++) {
      grow();
      await _frames(tester, 4);
      expect(position.pixels, closeTo(reading, 0.5));
    }
    await gesture.up();
    await _frames(tester, 50);
    final stopped = position.pixels;
    grow(append: true);
    await _frames(tester, 40);
    expect(position.pixels, closeTo(stopped, 0.5));
    await tester.tap(find.byKey(const ValueKey('streaming-below')));
    await _frames(tester, 80);
    expect(position.extentAfter, lessThan(1));
    grow();
    await _frames(tester, 80);
    expect(position.extentAfter, lessThan(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('manual scroll to bottom resumes following, wheel scroll pauses it', (tester) async {
    final position = await open(tester);
    await tester.sendEventToBinding(
      const PointerScrollEvent(position: Offset(150, 350), scrollDelta: Offset(0, -200), kind: PointerDeviceKind.mouse),
    );
    await _frames(tester, 30);
    final before = position.pixels;
    grow();
    await _frames(tester, 30);
    expect(position.pixels, closeTo(before, 0.5));
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -800));
    await _frames(tester, 90);
    expect(position.extentAfter, lessThan(1));
    grow();
    await _frames(tester, 80);
    expect(position.extentAfter, lessThan(1));
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
  });

  testWidgets('generation finishing hides dots and keeps the reading position', (tester) async {
    final position = await open(tester);
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 250));
    await _frames(tester, 50);
    expect(find.byKey(const ValueKey('streaming-below')), findsOneWidget);
    final before = position.pixels;
    app.chat.streaming = false;
    app.chat.applyExternal((c) => c);
    await _frames(tester);
    expect(position.pixels, closeTo(before, 0.5));
    expect(find.byKey(const ValueKey('streaming-below')), findsNothing);
    expect(find.byKey(const ValueKey('chat-navigation')), findsOneWidget);
  });

  testWidgets('variable-height history visits each question and assistant message', (tester) async {
    app.chat.applyExternal(
      (c) => c.copyWith(
        nodes: [
          for (var i = 0; i < 240; i++)
            MessageNode(
              id: 'long-$i',
              messages: [
                ChatMessage.text(
                  i % 3 == 0 ? Role.user : Role.assistant,
                  'message $i\n${List.generate(i % 9 + 1, (line) => 'variable line $line').join('\n')}',
                ),
              ],
            ),
        ],
      ),
    );
    final position = await open(tester);
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 250));
    await _frames(tester, 40);
    await tester.tap(find.byTooltip('到最顶部'));
    await _frames(tester, 100);
    expect(position.pixels, closeTo(0, 1));
    final previous = find.descendant(of: find.byTooltip('上一条消息'), matching: find.byType(InkWell));
    expect(tester.widget<InkWell>(previous).onTap, isNull);
    for (final index in [1, 2, 3]) {
      await tester.tap(find.byTooltip('下一条消息'));
      await _frames(tester, 55);
      final item = find.byWidgetPredicate((w) => w is MessageBubble && w.node.id == 'long-$index');
      expect(tester.getTopLeft(item).dy, closeTo(80, 1));
    }
    await tester.tap(find.byTooltip('上一条消息'));
    await _frames(tester, 55);
    final item = find.byWidgetPredicate((w) => w is MessageBubble && w.node.id == 'long-2');
    expect(tester.getTopLeft(item).dy, closeTo(80, 1));
    await tester.tap(find.byTooltip('到最底部'));
    await _frames(tester, 120);
    expect(position.extentAfter, lessThan(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('keyboard and composer resize preserve bottom following', (tester) async {
    final position = await open(tester);
    await tester.enterText(find.byType(TextField), 'draft\nline 2\nline 3\nline 4');
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await _frames(tester, 70);
    expect(position.extentAfter, lessThan(1));
    expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _frames(tester, 60);
    expect(position.extentAfter, lessThan(1));
    expect(tester.takeException(), isNull);
  });

  for (final dark in [false, true]) {
    testWidgets('navigation respects safe areas and reduced motion, dark=$dark', (tester) async {
      tester.view.padding = const FakeViewPadding(top: 28, bottom: 24);
      tester.view.viewPadding = const FakeViewPadding(top: 28, bottom: 24);
      final position = await open(tester, dark: dark, reduceMotion: true);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 220));
      await _frames(tester, 20);
      expect(
        tester.getRect(find.byKey(const ValueKey('chat-navigation'))).bottom,
        lessThan(tester.getRect(find.byType(Composer)).top),
      );
      expect(find.byKey(const ValueKey('streaming-below')), findsOneWidget);
      await capture(tester, dark ? 'chat-dark' : 'chat-light');
      await tester.tap(find.byTooltip('到最底部'));
      await _frames(tester, 20);
      expect(position.extentAfter, lessThan(1));
      expect(find.byKey(const ValueKey('chat-navigation')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
