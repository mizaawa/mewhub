import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/backup.dart';
import 'package:mewhub/data/models_misc.dart';
import 'package:mewhub/ui/pages/backup_browser_page.dart';
import 'package:mewhub/ui/pages/backup_restore.dart';
import 'package:mewhub/ui/settings/webdav_dialog.dart';
import 'package:mewhub/ui/theme.dart';

LocalBackup _local(String name, {DateTime? at, int size = 10}) =>
    LocalBackup(name: name, path: '/tmp/$name', size: size, modified: at ?? DateTime(2026, 1, 1));

WebDavFile _remote(String name, {DateTime? at, int size = 20}) =>
    WebDavFile(name, '/dav/$name', size, at ?? DateTime(2026, 1, 1));

Future<void> _deleteTree(Directory dir) async {
  // Windows occasionally reports errno 145 while a handle is still closing.
  for (var attempt = 0; attempt < 10; attempt++) {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
      return;
    } catch (_) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}

void main() {
  group('backup names', () {
    test('parse the YYYYMMDD_HHMM stamp and reject impossible values', () {
      expect(parseBackupTimestamp('mewhub_backup_20261204_0130.zip'), DateTime(2026, 12, 4, 1, 30));
      expect(parseBackupTimestamp('/dav/mewhub_backup_20261204_0130.zip'), DateTime(2026, 12, 4, 1, 30));
      expect(parseBackupTimestamp(r'C:\backups\mewhub_backup_20261204_0130.zip'), DateTime(2026, 12, 4, 1, 30));
      expect(parseBackupTimestamp('mewhub_backup_20261304_0130.zip'), isNull, reason: 'month 13');
      expect(parseBackupTimestamp('mewhub_backup_20261204_2560.zip'), isNull, reason: 'hour 25');
      expect(parseBackupTimestamp('notes.zip'), isNull);
    });

    test('fall back to the server mtime when the name has no stamp', () {
      final modified = DateTime.utc(2026, 2, 3, 4, 5);
      expect(
        BackupEntry(
          name: 'notes.zip',
          remote: _remote('notes.zip', at: modified),
        ).created,
        modified,
      );
    });

    test('refuse names that could escape the backup directory', () {
      expect(BackupLibrary.safeName('mewhub_backup_20261204_0130.zip'), 'mewhub_backup_20261204_0130.zip');
      expect(() => BackupLibrary.safeName('../evil.zip'), throwsArgumentError);
      expect(() => BackupLibrary.safeName(r'..\evil.zip'), throwsArgumentError);
      expect(() => BackupLibrary.safeName('dir/evil.zip'), throwsArgumentError);
      expect(() => BackupLibrary.safeName(''), throwsArgumentError);
      expect(() => BackupLibrary.safeName('..'), throwsArgumentError);
    });
  });

  group('merging local and remote listings', () {
    test('marks local-only, remote-only and both', () {
      final entries = mergeBackups(
        [_local('mewhub_backup_20261204_0100.zip')],
        [_remote('mewhub_backup_20261204_0100.zip'), _remote('mewhub_backup_20261205_0100.zip')],
      );
      expect(entries, hasLength(2));
      final both = entries.firstWhere((e) => e.name.endsWith('20261204_0100.zip'));
      expect(both.hasLocal, isTrue);
      expect(both.hasRemote, isTrue);
      expect(both.size, 10, reason: 'the local copy is what Apply restores');
      final remoteOnly = entries.firstWhere((e) => e.name.endsWith('20261205_0100.zip'));
      expect(remoteOnly.hasLocal, isFalse);
      expect(remoteOnly.hasRemote, isTrue);
    });

    test('sorts newest first, then by name descending', () {
      final entries = mergeBackups(
        [_local('mewhub_backup_20260101_0100.zip'), _local('mewhub_backup_20261204_0100.zip')],
        [_remote('mewhub_backup_20260301_0100.zip'), _remote('mewhub_backup_20261204_0200.zip')],
      );
      expect(entries.map((e) => e.name).toList(), [
        'mewhub_backup_20261204_0200.zip',
        'mewhub_backup_20261204_0100.zip',
        'mewhub_backup_20260301_0100.zip',
        'mewhub_backup_20260101_0100.zip',
      ]);
    });

    test('a repeated remote row does not duplicate the entry', () {
      final entries = mergeBackups(const [], [
        _remote('mewhub_backup_20261204_0100.zip'),
        _remote('mewhub_backup_20261204_0100.zip'),
      ]);
      expect(entries, hasLength(1));
    });
  });

  group('searching', () {
    final entry = BackupEntry(
      name: 'mewhub_backup_20261204_0130.zip',
      local: _local('mewhub_backup_20261204_0130.zip'),
    );

    test('matches the file name, the displayed date, and bare digits', () {
      expect(backupMatches(entry, ''), isTrue);
      expect(backupMatches(entry, '20261204'), isTrue);
      expect(backupMatches(entry, '2026-12-04'), isTrue);
      expect(backupMatches(entry, '0130'), isTrue);
      expect(backupMatches(entry, 'backup_2026'), isTrue);
      expect(backupMatches(entry, '2025-01-01'), isFalse);
      expect(backupMatches(entry, 'zzz'), isFalse);
    });
  });

  group('pagination', () {
    test('counts at least one page and clamps the requested page', () {
      expect(backupPageCount(0), 1);
      expect(backupPageCount(10), 1);
      expect(backupPageCount(11), 2);
      expect(backupPageCount(20), 2);
      expect(backupPageCount(21), 3);

      final items = List<int>.generate(25, (i) => i);
      expect(backupPageSlice(items, 0), items.sublist(0, 10));
      expect(backupPageSlice(items, 2), items.sublist(20));
      expect(backupPageSlice(items, 99), items.sublist(20), reason: 'out of range clamps to the last page');
      expect(backupPageSlice(items, -3), items.sublist(0, 10));
      expect(backupPageSlice(const <int>[], 4), isEmpty);
    });
  });

  group('local library', () {
    test('saves, lists, reads and deletes archives under AppPaths.backups', () async {
      final root = await Directory.systemTemp.createTemp('mewhub_backups_test');
      addTearDown(() => _deleteTree(root));
      AppPaths.support = root;
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      final file = await BackupLibrary.save('mewhub_backup_20261204_0130.zip', bytes);
      expect(await file.exists(), isTrue);
      expect(file.parent.path, AppPaths.backups.path);

      final listed = await BackupLibrary.list();
      expect(listed.single.name, 'mewhub_backup_20261204_0130.zip');
      expect(listed.single.size, 4);
      expect(await BackupLibrary.read(listed.single.name), bytes);

      await File('${AppPaths.backups.path}/notes.txt').writeAsString('ignore me');
      expect((await BackupLibrary.list()).map((e) => e.name), ['mewhub_backup_20261204_0130.zip']);

      await BackupLibrary.delete(listed.single.name);
      expect(await BackupLibrary.list(), isEmpty);
    });
  });

  group('backup row actions', () {
    BackupEntry entry({bool local = false, bool remote = false, String name = 'mewhub_backup_20261204_0130.zip'}) =>
        BackupEntry(name: name, local: local ? _local(name) : null, remote: remote ? _remote(name) : null);

    Future<void> pumpTile(
      WidgetTester tester,
      BackupEntry item, {
      bool busy = false,
      bool downloading = false,
      double? progress,
      double width = 420,
      double textScale = 1,
    }) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: Scaffold(
            body: BackupTile(
              entry: item,
              busy: busy,
              downloading: downloading,
              downloadValue: progress,
              onApply: () {},
              onDownload: () {},
              onDeleteLocal: () {},
              onDeleteCloud: () {},
            ),
          ),
        ),
      );
    }

    testWidgets('a local copy offers Apply and Delete local', (tester) async {
      await pumpTile(tester, entry(local: true, remote: true));
      expect(find.text('应用'), findsOneWidget);
      expect(find.text('下载'), findsNothing);
      expect(find.byTooltip('删除本地'), findsOneWidget);
      expect(find.byTooltip('删除云端'), findsNothing);
    });

    testWidgets('a narrow screen with large text keeps both actions intact', (tester) async {
      await pumpTile(tester, entry(remote: true), width: 280, textScale: 2);
      expect(tester.takeException(), isNull);
      await pumpTile(tester, entry(local: true), width: 280, textScale: 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a remote-only archive offers Download and Delete cloud', (tester) async {
      await pumpTile(tester, entry(remote: true));
      expect(find.text('下载'), findsOneWidget);
      expect(find.text('应用'), findsNothing);
      expect(find.byTooltip('删除云端'), findsOneWidget);
      expect(find.byTooltip('删除本地'), findsNothing);
    });

    testWidgets('after the download saves a local copy the row flips to Apply', (tester) async {
      await pumpTile(tester, entry(remote: true));
      expect(find.text('下载'), findsOneWidget);

      // The page re-merges the listing once the download is saved; the same
      // name now has a local copy and the row must switch without a reload.
      await pumpTile(tester, entry(local: true, remote: true));
      expect(find.text('应用'), findsOneWidget);
      expect(find.byTooltip('删除本地'), findsOneWidget);
    });

    testWidgets('while downloading the row shows progress instead of buttons', (tester) async {
      await pumpTile(tester, entry(remote: true), downloading: true, progress: 0.42);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('正在下载 42%'), findsOneWidget);
      expect(find.text('下载'), findsNothing);
      expect(find.byTooltip('删除云端'), findsNothing);
    });

    testWidgets('an unknown total still reads as downloading', (tester) async {
      await pumpTile(tester, entry(remote: true), downloading: true);
      expect(find.text('正在下载…'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets('busy rows disable both actions', (tester) async {
      final item = entry(local: true);
      await pumpTile(tester, item, busy: true);
      final delete = tester.widget<IconButton>(find.byKey(ValueKey('backup-${item.name}-delete')));
      final apply = tester.widget<FilledButton>(find.byKey(ValueKey('backup-${item.name}-primary')));
      expect(delete.onPressed, isNull);
      expect(apply.onPressed, isNull);
    });

    testWidgets('live download transferProgress renders percentage, bytes, speed and cancel action', (tester) async {
      var cancelled = false;
      final item = entry(remote: true);
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: BackupTile(
              entry: item,
              busy: true,
              downloading: true,
              transferProgress: const BackupTransferProgress(
                phase: BackupTransferPhase.downloading,
                transferredBytes: 12 * 1024 * 1024,
                totalBytes: 20 * 1024 * 1024,
                bytesPerSecond: 3.5 * 1024 * 1024,
              ),
              onApply: () {},
              onDownload: () {},
              onCancelDownload: () => cancelled = true,
              onDeleteLocal: () {},
              onDeleteCloud: () {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('正在下载 60%'), findsOneWidget);
      expect(find.text('12.0 MB / 20.0 MB'), findsOneWidget);
      expect(find.text('3.50 MB/s'), findsOneWidget);
      expect(find.byType(BackupTransferProgressBar), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('backup-${item.name}-cancel')));
      expect(cancelled, isTrue);
    });

    testWidgets('downloading tile with live speed stays overflow-free on a narrow screen at 2x text', (tester) async {
      tester.view.physicalSize = const Size(280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final item = entry(remote: true);
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.dark(0),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(2), disableAnimations: true),
            child: child!,
          ),
          home: Scaffold(
            body: BackupTile(
              entry: item,
              busy: true,
              downloading: true,
              transferProgress: const BackupTransferProgress(
                phase: BackupTransferPhase.downloading,
                transferredBytes: 12 * 1024 * 1024,
                totalBytes: 20 * 1024 * 1024,
                bytesPerSecond: 3.5 * 1024 * 1024,
              ),
              onApply: () {},
              onDownload: () {},
              onCancelDownload: () {},
              onDeleteLocal: () {},
              onDeleteCloud: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('BackupTransferProgressCard and BackupTransferDialog', () {
    testWidgets('transitions cleanly through preparing, archiving, uploading, finalizing and completed', (
      tester,
    ) async {
      var cancelled = false;
      final notifier = ValueNotifier<BackupTransferProgress>(
        const BackupTransferProgress(phase: BackupTransferPhase.preparing, indeterminate: true),
      );
      addTearDown(notifier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: BackupTransferDialog(
              progress: notifier,
              kind: BackupTransferKind.upload,
              fileName: 'mewhub_backup_20261224_131000.zip',
              onCancel: () => cancelled = true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text(MewL10n.backupPhasePreparing), findsOneWidget);
      expect(find.text('…'), findsOneWidget);
      expect(find.byKey(const ValueKey('backup-transfer-cancel')), findsOneWidget);

      notifier.value = const BackupTransferProgress(
        phase: BackupTransferPhase.archiving,
        fraction: 0.45,
        completedItems: 2,
        totalItems: 4,
      );
      await tester.pumpAndSettle();
      expect(find.text(MewL10n.backupPhaseArchiving), findsOneWidget);
      expect(find.text('45%'), findsOneWidget);
      expect(find.text('2 / 4 项'), findsOneWidget);

      notifier.value = const BackupTransferProgress(
        phase: BackupTransferPhase.uploading,
        transferredBytes: 12 * 1024 * 1024,
        totalBytes: 20 * 1024 * 1024,
        bytesPerSecond: 3.2 * 1024 * 1024,
      );
      await tester.pumpAndSettle();
      expect(find.text(MewL10n.backupPhaseUploading), findsOneWidget);
      expect(find.text('60%'), findsOneWidget);
      expect(find.text('12.0 MB / 20.0 MB'), findsOneWidget);
      expect(find.text('3.20 MB/s'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('backup-transfer-cancel')));
      expect(cancelled, isTrue);

      notifier.value = const BackupTransferProgress(
        phase: BackupTransferPhase.finalizing,
        transferredBytes: 20 * 1024 * 1024,
        totalBytes: 20 * 1024 * 1024,
        indeterminate: true,
      );
      await tester.pump();
      expect(find.text(MewL10n.backupPhaseFinalizing), findsOneWidget);
      expect(find.byKey(const ValueKey('backup-transfer-cancel')), findsNothing);

      notifier.value = const BackupTransferProgress(
        phase: BackupTransferPhase.completed,
        transferredBytes: 20 * 1024 * 1024,
        totalBytes: 20 * 1024 * 1024,
        fraction: 1.0,
      );
      await tester.pumpAndSettle();
      expect(find.text(MewL10n.backupPhaseCompleted), findsOneWidget);
      expect(find.text('100%'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('shows failure detail and close button, and settles in dark reduced-motion mode', (tester) async {
      var closed = false;
      final notifier = ValueNotifier<BackupTransferProgress>(
        const BackupTransferProgress(phase: BackupTransferPhase.preparing, indeterminate: true),
      );
      addTearDown(notifier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.dark(2),
          builder: (context, child) =>
              MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: child!),
          home: Scaffold(
            body: BackupTransferDialog(
              progress: notifier,
              kind: BackupTransferKind.restore,
              onClose: () => closed = true,
            ),
          ),
        ),
      );
      // Indeterminate phase settles cleanly when reduced motion is enabled.
      await tester.pumpAndSettle();
      expect(find.text(MewL10n.backupPhasePreparing), findsOneWidget);

      notifier.value = const BackupTransferProgress(
        phase: BackupTransferPhase.failed,
        detail: 'HTTP 507: Insufficient Storage',
      );
      await tester.pumpAndSettle();
      expect(find.text(MewL10n.backupPhaseFailed), findsOneWidget);
      expect(find.text('HTTP 507: Insufficient Storage'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('backup-transfer-close')));
      expect(closed, isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('WebDAV server dialog', () {
    Future<void> open(WidgetTester tester, WebDavConfig initial, void Function(WebDavConfig?) save) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                save(await showWebDavDialog(context, initial));
              },
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('collects URL, account, password and folder in one dialog without autofocus', (tester) async {
      WebDavConfig? result;
      await open(tester, const WebDavConfig(), (value) => result = value);
      expect(find.byType(TextField), findsNWidgets(4));
      final urlField = tester.widget<TextField>(find.byKey(const ValueKey('webdav-url')));
      expect(urlField.autofocus, isFalse);
      expect(FocusManager.instance.primaryFocus?.context?.widget, isNot(isA<EditableText>()));

      await tester.enterText(find.byKey(const ValueKey('webdav-url')), ' https://dav.example/ ');
      await tester.enterText(find.byKey(const ValueKey('webdav-username')), ' alice ');
      await tester.enterText(find.byKey(const ValueKey('webdav-password')), 'secret');
      await tester.enterText(find.byKey(const ValueKey('webdav-path')), ' daily ');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(find.text('open'), findsOneWidget);
      expect(result?.url, 'https://dav.example/');
      expect(result?.username, 'alice');
      expect(result?.password, 'secret');
      expect(result?.path, 'daily');
    });

    testWidgets('rejects a URL without an http(s) scheme', (tester) async {
      WebDavConfig? result;
      await open(tester, const WebDavConfig(), (value) => result = value);
      await tester.enterText(find.byKey(const ValueKey('webdav-url')), 'dav.example');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.text('请填写完整的 http(s):// 服务器地址'), findsOneWidget);
      expect(find.byType(TextField), findsNWidgets(4), reason: 'the dialog stays open');
      expect(result, isNull);
    });

    testWidgets('clearing the folder falls back to the default', (tester) async {
      WebDavConfig? result;
      await open(tester, const WebDavConfig(url: 'https://dav.example', path: 'old'), (value) => result = value);
      await tester.enterText(find.byKey(const ValueKey('webdav-path')), ' ');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(result?.path, 'mewhub_backups');
    });

    testWidgets('test connection button validates URL and displays status badge', (tester) async {
      await open(tester, const WebDavConfig(), (_) {});
      expect(find.text(MewL10n.webdavNotConfigured), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('webdav-url')), 'invalid-url');
      await tester.tap(find.byKey(const ValueKey('webdav-test')));
      await tester.pumpAndSettle();
      expect(find.text('请填写完整的 http(s):// 服务器地址'), findsOneWidget);
    });
  });
}
