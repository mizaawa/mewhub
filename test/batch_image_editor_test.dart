import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/core/attachments.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/ui/chat/composer.dart';
import 'package:mewhub/ui/chat/image_editor.dart';
import 'package:mewhub/ui/theme.dart';

const _canvasKey = ValueKey('image-editor-canvas');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory sandbox;
  late String fileA;
  late String fileB;
  late String fileC;
  late String dataUriA;
  late String dataUriB;

  setUp(() async {
    I18n.apply(AppLang.zh);
    sandbox = await Directory.systemTemp.createTemp('mewhub_batch_image_editor_');
    AppPaths.support = sandbox;
    AppPaths.cache = sandbox;
    await AppPaths.files.create(recursive: true);

    final bytesA = await _splitPng(120, 80, const Color(0xFFE53935), const Color(0xFF43A047));
    final bytesB = await _splitPng(90, 60, const Color(0xFF1E88E5), const Color(0xFFFDD835));
    final bytesC = await _splitPng(100, 70, const Color(0xFF8E24AA), const Color(0xFFFB8C00));

    fileA = await Attachments.storeBytes(bytesA, 'png');
    fileB = await Attachments.storeBytes(bytesB, 'png');
    fileC = await Attachments.storeBytes(bytesC, 'png');
    dataUriA = 'data:image/png;base64,${base64Encode(bytesA)}';
    dataUriB = 'data:image/png;base64,${base64Encode(bytesB)}';
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/image_picker'),
      null,
    );
    if (await sandbox.exists()) await sandbox.delete(recursive: true);
  });

  CropGeometry activeGeometry(WidgetTester tester) {
    final paint = tester.widget<CustomPaint>(find.byKey(_canvasKey));
    return (paint.painter! as dynamic).crop as CropGeometry;
  }

  Future<List<String>?> openBatchHost(
    WidgetTester tester, {
    required List<String> urls,
    int initialIndex = 0,
    Size viewport = const Size(400, 820),
    ThemeData? theme,
  }) async {
    tester.view.physicalSize = viewport;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    List<String>? result;
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        theme: theme ?? MewTheme.light(0),
        home: _BatchHost(urls: urls, initialIndex: initialIndex, onResult: (r) => result = r),
      ),
    );
    await tester.tap(find.text('Open batch'));
    await _waitFor(tester, find.byKey(_canvasKey));
    return result;
  }

  testWidgets('single-image ImageEditorPage preserves lossless file passthrough when untouched', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    String? saved;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                saved = await Navigator.of(context).push<String>(
                  MaterialPageRoute(fullscreenDialog: true, builder: (_) => ImageEditorPage(imageUrl: fileA)),
                );
              },
              child: const Text('Open single'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open single'));
    await _waitFor(tester, find.byKey(_canvasKey));
    expect(find.byKey(const ValueKey('batch-editor-filmstrip')), findsNothing);
    expect(find.byKey(const ValueKey('batch-editor-counter')), findsNothing);

    await tester.runAsync(() => tester.tap(find.byKey(const ValueKey('image-editor-confirm'))));
    await _waitFor(tester, find.text('Open single'));

    expect(saved, fileA, reason: 'untouched stored file is returned directly without lossy re-encoding');
    expect(tester.takeException(), isNull);
  });

  testWidgets('batch editor preserves independent per-image crop, rotation, aspect, and order across switches', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    List<String>? saved;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: _BatchHost(urls: [fileA, fileB, fileC], onResult: (r) => saved = r),
      ),
    );

    await tester.tap(find.text('Open batch'));
    await _waitFor(tester, find.byKey(_canvasKey));

    // Header and ordered filmstrip show all 3 images in exact order.
    expect(find.text('1 / 3'), findsOneWidget);
    expect(find.text('完成 (3)'), findsOneWidget);
    expect(find.byKey(const ValueKey('batch-editor-filmstrip')), findsOneWidget);
    for (var i = 0; i < 3; i++) {
      expect(find.byKey(ValueKey('batch-editor-thumb-$i')), findsOneWidget);
      expect(find.byKey(ValueKey('batch-editor-order-$i')), findsOneWidget);
    }

    // Edit photo 1: rotate 90° clockwise + 1:1 square.
    await tester.tap(find.byKey(const ValueKey('image-editor-rotate')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('image-editor-aspect-square')));
    await tester.pumpAndSettle();
    expect(activeGeometry(tester).quarterTurns, 1);
    expect(activeGeometry(tester).aspect, CropAspect.square);
    expect(find.byKey(const ValueKey('batch-editor-edited-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('batch-editor-edited-1')), findsNothing);
    expect(find.byKey(const ValueKey('batch-editor-edited-2')), findsNothing);
    expect(find.text('已编辑 1/3'), findsOneWidget);

    // Jump straight to photo 3 via filmstrip thumbnail.
    await tester.tap(find.byKey(const ValueKey('batch-editor-thumb-2')));
    await _waitUntil(
      tester,
      () => find.text('3 / 3').evaluate().isNotEmpty && find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    expect(activeGeometry(tester).quarterTurns, 0);
    expect(activeGeometry(tester).aspect, CropAspect.free);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('image-editor-reset'))).onPressed, isNull);

    // Edit photo 3: pick 1:1 square (100x70 -> 70x70).
    await tester.tap(find.byKey(const ValueKey('image-editor-aspect-square')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-editor-edited-2')), findsOneWidget);
    expect(find.text('已编辑 2/3'), findsOneWidget);

    // Step back via prev chevron to photo 2 (untouched), then to photo 1.
    await tester.tap(find.byKey(const ValueKey('batch-editor-prev')));
    await _waitUntil(
      tester,
      () => find.text('2 / 3').evaluate().isNotEmpty && find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    expect(activeGeometry(tester).quarterTurns, 0);
    expect(activeGeometry(tester).aspect, CropAspect.free);
    expect(find.byKey(const ValueKey('batch-editor-edited-1')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('batch-editor-prev')));
    await _waitUntil(
      tester,
      () => find.text('1 / 3').evaluate().isNotEmpty && find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    // Photo 1 state is completely intact!
    expect(activeGeometry(tester).quarterTurns, 1);
    expect(activeGeometry(tester).aspect, CropAspect.square);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('image-editor-reset'))).onPressed, isNotNull);

    // Confirm batch export.
    await tester.runAsync(() => tester.tap(find.byKey(const ValueKey('image-editor-confirm'))));
    await _waitFor(tester, find.text('Open batch'));

    expect(saved, isNotNull);
    expect(saved, hasLength(3));
    expect(saved![0], isNot(fileA), reason: 'edited photo 1 was rendered to a new file');
    expect(saved![1], fileB, reason: 'untouched photo 2 was passed through losslessly');
    expect(saved![2], isNot(fileC), reason: 'edited photo 3 was rendered to a new file');

    final size0 = await tester.runAsync(() => _imageSize(AppPaths.resolve(saved![0])));
    final size1 = await tester.runAsync(() => _imageSize(AppPaths.resolve(saved![1])));
    final size2 = await tester.runAsync(() => _imageSize(AppPaths.resolve(saved![2])));
    expect(size0, const Size(80, 80));
    expect(size1, const Size(90, 60));
    expect(size2, const Size(70, 70));
    expect(tester.takeException(), isNull);
  });

  testWidgets('reordering and removing photos updates order, preserves edits, and exports in final sequence', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    List<String>? saved;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: _BatchHost(urls: [fileA, fileB, fileC], onResult: (r) => saved = r),
      ),
    );

    await tester.tap(find.text('Open batch'));
    await _waitFor(tester, find.byKey(_canvasKey));

    // Rotate photo A (currently index 0 -> 120x80 becomes 80x120).
    await tester.tap(find.byKey(const ValueKey('image-editor-rotate')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-editor-edited-0')), findsOneWidget);

    // Move photo A right -> sequence becomes [B, A, C], active index becomes 1 (2 / 3).
    await tester.tap(find.byKey(const ValueKey('batch-editor-move-right')));
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    expect(find.byKey(const ValueKey('batch-editor-edited-0')), findsNothing);
    expect(find.byKey(const ValueKey('batch-editor-edited-1')), findsOneWidget);
    expect(activeGeometry(tester).quarterTurns, 1);

    // Jump to photo C (index 2) and remove it via active thumbnail remove badge.
    await tester.tap(find.byKey(const ValueKey('batch-editor-next')));
    await _waitUntil(
      tester,
      () => find.text('3 / 3').evaluate().isNotEmpty && find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    await tester.tap(find.byKey(const ValueKey('batch-editor-remove-2')));
    await tester.pumpAndSettle();

    // Remaining sequence is [B, A], active falls back to index 1 (photo A, still rotated!).
    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.text('完成 (2)'), findsOneWidget);
    expect(activeGeometry(tester).quarterTurns, 1);
    expect(find.byKey(const ValueKey('batch-editor-edited-1')), findsOneWidget);

    // Confirm and verify exported order is [B (untouched 90x60), A (rotated 80x120)].
    await tester.runAsync(() => tester.tap(find.byKey(const ValueKey('image-editor-confirm'))));
    await _waitFor(tester, find.text('Open batch'));

    expect(saved, hasLength(2));
    expect(saved![0], fileB);
    expect(saved![1], isNot(fileA));
    final size0 = await tester.runAsync(() => _imageSize(AppPaths.resolve(saved![0])));
    final size1 = await tester.runAsync(() => _imageSize(AppPaths.resolve(saved![1])));
    expect(size0, const Size(90, 60));
    expect(size1, const Size(80, 120));
    expect(tester.takeException(), isNull);
  });

  testWidgets('removing down to 1 photo collapses filmstrip while keeping the remaining edit intact', (tester) async {
    tester.view.physicalSize = const Size(400, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    List<String>? saved;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: _BatchHost(urls: [fileA, fileB], onResult: (r) => saved = r),
      ),
    );

    await tester.tap(find.text('Open batch'));
    await _waitFor(tester, find.byKey(_canvasKey));

    // Edit photo A to 1:1 square.
    await tester.tap(find.byKey(const ValueKey('image-editor-aspect-square')));
    await tester.pumpAndSettle();

    // Switch to photo B and remove it.
    await tester.tap(find.byKey(const ValueKey('batch-editor-thumb-1')));
    await _waitUntil(
      tester,
      () => find.text('2 / 2').evaluate().isNotEmpty && find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    await tester.tap(find.byKey(const ValueKey('batch-editor-remove-1')));
    await tester.pumpAndSettle();

    // Filmstrip collapses; photo A retains its 1:1 square crop after canvas grows!
    expect(find.byKey(const ValueKey('batch-editor-filmstrip')), findsNothing);
    expect(activeGeometry(tester).aspect, CropAspect.square);

    await tester.runAsync(() => tester.tap(find.byKey(const ValueKey('image-editor-confirm'))));
    await _waitFor(tester, find.text('Open batch'));

    expect(saved, hasLength(1));
    final size = await tester.runAsync(() => _imageSize(AppPaths.resolve(saved!.single)));
    expect(size, const Size(80, 80));
    expect(tester.takeException(), isNull);
  });

  testWidgets('reset affects only the active photo and batch passthrough keeps untouched data URI directly', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    List<String>? saved;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                saved = await Navigator.of(context).push<List<String>>(
                  MaterialPageRoute(
                    fullscreenDialog: true,
                    builder: (_) => ImageEditorPage.batch(imageUrls: [dataUriA, dataUriB]),
                  ),
                );
              },
              child: const Text('Open data batch'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open data batch'));
    await _waitFor(tester, find.byKey(_canvasKey));

    // Rotate photo 1, switch to photo 2, rotate and then reset photo 2.
    await tester.tap(find.byKey(const ValueKey('image-editor-rotate')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-editor-thumb-1')));
    await _waitUntil(
      tester,
      () => find.text('2 / 2').evaluate().isNotEmpty && find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    await tester.tap(find.byKey(const ValueKey('image-editor-rotate')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-editor-edited-1')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('image-editor-reset')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-editor-edited-1')), findsNothing);
    expect(find.byKey(const ValueKey('batch-editor-edited-0')), findsOneWidget);

    await tester.runAsync(() => tester.tap(find.byKey(const ValueKey('image-editor-confirm'))));
    await _waitFor(tester, find.text('Open data batch'));

    expect(saved, hasLength(2));
    expect(saved![0], isNot(dataUriA));
    expect(saved![1], dataUriB, reason: 'untouched data URI is returned directly without re-encoding');
    final size0 = await tester.runAsync(() => _imageSize(AppPaths.resolve(saved![0])));
    expect(size0, const Size(80, 120));
    expect(tester.takeException(), isNull);
  });

  testWidgets('batch editor renders cleanly without overflow on narrow mobile (360px) light/dark and desktop EN', (
    tester,
  ) async {
    // 1. Narrow mobile Light (360x740)
    await openBatchHost(
      tester,
      urls: [fileA, fileB, fileC, fileA],
      viewport: const Size(360, 740),
      theme: MewTheme.light(0),
    );
    expect(find.text('1 / 4'), findsOneWidget);
    expect(find.text('完成 (4)'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 2. Narrow mobile Dark (360x740)
    await openBatchHost(
      tester,
      urls: [fileA, fileB, fileC, fileA],
      viewport: const Size(360, 740),
      theme: MewTheme.dark(0),
    );
    expect(find.text('1 / 4'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 3. Desktop English (1280x800)
    I18n.apply(AppLang.en);
    await openBatchHost(
      tester,
      urls: [fileA, fileB, fileC, fileA],
      viewport: const Size(1280, 800),
      theme: MewTheme.light(2),
    );
    expect(find.text('Done (4)'), findsOneWidget);
    expect(find.text('Photo 1 · Edit in order'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('composer multi-image gallery pick opens batch editor once, cleans temps, and supports tray re-edit', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // Clean initial files dir so we can verify exact file lifecycle.
    final extDir = Directory.systemTemp.createTempSync('mewhub_external_gallery_');
    addTearDown(() {
      if (extDir.existsSync()) extDir.deleteSync(recursive: true);
    });
    final src1 = File('${extDir.path}/p1.png')..writeAsBytesSync(File(AppPaths.resolve(fileA)).readAsBytesSync());
    final src2 = File('${extDir.path}/p2.png')..writeAsBytesSync(File(AppPaths.resolve(fileB)).readAsBytesSync());
    final src3 = File('${extDir.path}/p3.png')..writeAsBytesSync(File(AppPaths.resolve(fileC)).readAsBytesSync());
    for (final entity in AppPaths.files.listSync()) {
      entity.deleteSync();
    }

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/image_picker'),
      (call) async {
        if (call.method == 'retrieve') return null;
        expect(call.method, 'pickMultiImage');
        return [src1.path, src2.path, src3.path];
      },
    );

    final sent = <List<Part>>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: Composer(
              settings: AppSettings(currentAssistantId: 'test'),
              generating: false,
              onSend: (parts) async => sent.add(parts),
              onStop: () {},
              modelLabel: 'claude-sonnet-4-20250514',
              providerLabel: 'Anthropic',
              onPickModel: () {},
              searchEnabled: false,
              onToggleSearch: () {},
              reasoning: ReasoningLevel.persistent,
              onReasoning: (_) {},
              supportsReasoning: true,
              supportsVision: true,
              onCompress: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'narrow 360px composer with persistent reasoning has zero overflow');

    // Open "+" panel and pick 3 gallery photos.
    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('相册')));
    await _waitUntil(
      tester,
      () =>
          find.byKey(const ValueKey('composer-batch-photo-editor')).evaluate().isNotEmpty &&
          find.byKey(_canvasKey).evaluate().isNotEmpty,
    );

    // Edit photo 1 (rotate), jump to photo 2 and remove it, leaving [edited1, untouched3].
    expect(find.text('1 / 3'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('image-editor-rotate')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-editor-thumb-1')));
    await _waitUntil(
      tester,
      () => find.text('2 / 3').evaluate().isNotEmpty && find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    await tester.tap(find.byKey(const ValueKey('batch-editor-remove-1')));
    await _waitUntil(
      tester,
      () => find.text('完成 (2)').evaluate().isNotEmpty && find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    expect(find.text('完成 (2)'), findsOneWidget);

    await tester.runAsync(() => tester.tap(find.byKey(const ValueKey('image-editor-confirm'))));
    await _waitUntil(
      tester,
      () =>
          find.byType(Composer).evaluate().isNotEmpty &&
          find
              .descendant(of: find.byType(Composer), matching: find.byType(CircularProgressIndicator))
              .evaluate()
              .isEmpty,
    );

    expect(find.descendant(of: find.byType(Composer), matching: find.byType(Image)), findsNWidgets(2));
    // Exactly 2 files remain in AppPaths.files (replaced original p1 and removed p2 were cleaned up!).
    expect(AppPaths.files.listSync(), hasLength(2));

    // Tap the 2nd attached image in the composer tray to reopen the batch editor directly at photo 2!
    await tester.tap(find.byKey(const ValueKey('composer-attachment-image-1')));
    await _waitUntil(
      tester,
      () =>
          find.byKey(const ValueKey('composer-batch-photo-editor')).evaluate().isNotEmpty &&
          find.text('2 / 2').evaluate().isNotEmpty &&
          find.byKey(_canvasKey).evaluate().isNotEmpty,
    );
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.runAsync(() => tester.tap(find.byKey(const ValueKey('image-editor-close'))));
    await _waitUntil(tester, () => find.byType(Composer).evaluate().isNotEmpty);

    // Send and verify exact dimensions and order: [80x120 rotated p1, 100x70 untouched p3].
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(sent, hasLength(1));
    final images = sent.single.whereType<ImagePart>().toList();
    expect(images, hasLength(2));
    final firstSize = await tester.runAsync(() => _imageSize(AppPaths.resolve(images[0].url)));
    final secondSize = await tester.runAsync(() => _imageSize(AppPaths.resolve(images[1].url)));
    expect(firstSize, const Size(80, 120));
    expect(secondSize, const Size(100, 70));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}

class _BatchHost extends StatelessWidget {
  const _BatchHost({required this.urls, required this.onResult, this.initialIndex = 0});

  final List<String> urls;
  final int initialIndex;
  final ValueChanged<List<String>?> onResult;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: ElevatedButton(
          onPressed: () async {
            final result = await Navigator.of(context).push<List<String>>(
              MaterialPageRoute(
                fullscreenDialog: true,
                builder: (_) => ImageBatchEditorPage(imageUrls: urls, initialIndex: initialIndex),
              ),
            );
            onResult(result);
          },
          child: const Text('Open batch'),
        ),
      ),
    );
  }
}

Future<Size> _imageSize(String path) async {
  final codec = await ui.instantiateImageCodec(await File(path).readAsBytes());
  final frame = await codec.getNextFrame();
  final size = Size(frame.image.width.toDouble(), frame.image.height.toDouble());
  frame.image.dispose();
  codec.dispose();
  return size;
}

Future<Uint8List> _splitPng(int width, int height, Color left, Color right) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(Rect.fromLTWH(0, 0, width / 2, height.toDouble()), Paint()..color = left);
  canvas.drawRect(Rect.fromLTWH(width / 2, 0, width / 2, height.toDouble()), Paint()..color = right);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 120; i++) {
    await tester.runAsync(() async {
      await tester.pump(const Duration(milliseconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    if (finder.evaluate().isNotEmpty) {
      await tester.pumpAndSettle();
      return;
    }
  }
  expect(finder, findsOneWidget);
}

Future<void> _waitUntil(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 150; i++) {
    await tester.runAsync(() async {
      await tester.pump(const Duration(milliseconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    if (ready()) {
      await tester.pumpAndSettle();
      return;
    }
  }
  expect(ready(), isTrue, reason: 'Async UI state did not settle in time');
}
